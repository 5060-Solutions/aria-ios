import AriaKit
import Foundation

/// The company directory on the iPhone: everyone's name, title and photo,
/// and the groups that can be called, for the Contacts tab's Company list
/// and for naming callers in CallKit, the call screen, History and Messages.
///
/// Refetched when the app comes to the foreground, when the event stream
/// connects, and when it says `directory_changed`; each fetch is a 304 when
/// nothing changed. Kept sealed on disk like call history. A PBX without the
/// directory (404/405) hides every directory surface.
@MainActor
final class CompanyDirectory: ObservableObject {
    /// The store behind `shared`: thread-safe, so CallKit can look a caller
    /// up synchronously off the main actor.
    nonisolated static let liveStore = DirectoryStore(
        scope: { CompanyDirectory.currentScope() },
        backend: liveBackend,
        persistence: livePersistence
    )

    /// The PBX, or in fixture mode with a late directory a stand-in that
    /// answers after a pause.
    private nonisolated static var liveBackend: DirectoryBackend {
        #if DEBUG
        if FixtureMode.hasLateDirectory { return FixtureDirectoryBackend() }
        #endif
        return PbxDirectoryBackend()
    }

    /// The sealed copy on disk; a fixture keeps none.
    private nonisolated static var livePersistence: DirectoryPersistence? {
        #if DEBUG
        if FixtureMode.isActive { return nil }
        #endif
        return SealedDirectoryPersistence.standard()
    }

    static let shared = CompanyDirectory(store: liveStore)

    @Published private(set) var entries: [DirectoryEntry] = []
    @Published private(set) var isAvailable = true
    /// The PBX has no `/me/photo` route: Your Photo is hidden.
    @Published private(set) var photoRouteMissing = false
    /// Bumped when a photo is replaced, so views showing it ask again.
    @Published private(set) var photoGeneration = 0

    nonisolated let store: DirectoryStore
    /// Whether a personal (address book) contact names this number: those
    /// win over the directory, photo included.
    private let hasPersonalContact: (String) -> Bool

    init(store: DirectoryStore,
         hasPersonalContact: @escaping (String) -> Bool = { CallerNames.shared.contactName(for: $0) != nil }) {
        self.store = store
        self.hasPersonalContact = hasPersonalContact
        store.onChange = { [weak self] in
            Task { @MainActor in self?.sync() }
        }
        sync()
    }

    /// The signed-in account: the API and the tenant. Nil when signed out
    /// (and in fixture mode, which has no PBX, except for the stand-in a
    /// late-directory fixture answers from).
    nonisolated static func currentScope(defaults: UserDefaults = .standard) -> String? {
        if FixtureMode.isActive { return FixtureMode.hasLateDirectory ? "fixture" : nil }
        let api = defaults.string(forKey: AccountSettings.Key.apiUrl) ?? ""
        let tenant = defaults.string(forKey: AccountSettings.Key.tenantId) ?? ""
        guard !api.isEmpty, !tenant.isEmpty else { return nil }
        return api + "|" + tenant
    }

    func sync() {
        let next = store.entries
        if next != entries { entries = next }
        let available = store.isAvailable
        if available != isAvailable { isAvailable = available }
    }

    // MARK: Lists

    /// Whether the Contacts tab offers the Company list.
    var hasDirectory: Bool { isAvailable && !entries.isEmpty }
    var people: [DirectoryEntry] { entries.filter(\.isPerson) }
    var groups: [DirectoryEntry] { entries.filter { !$0.isPerson } }

    /// The signed-in person's own entry.
    var ownEntry: DirectoryEntry? {
        guard let id = UserDefaults.standard.string(forKey: AccountSettings.Key.extensionId), !id.isEmpty else {
            return nil
        }
        return entries.first { $0.extensionId == id }
    }

    // MARK: Caller ID

    /// The directory's name for a number or SIP URI.
    nonisolated func name(for uri: String) -> String? {
        store.entry(for: uri)?.displayName
    }

    /// The entry whose photo stands for `uri`: none when a personal contact
    /// has the number, since the address book wins.
    func photoEntry(for uri: String) -> DirectoryEntry? {
        guard !uri.isEmpty, !hasPersonalContact(uri), let entry = store.entry(for: uri), entry.photo != nil else {
            return nil
        }
        return entry
    }

    func cachedPhoto(for uri: String, size: DirectoryPhotoSize) -> Data? {
        photoEntry(for: uri).flatMap { store.cachedPhoto(for: $0, size: size) }
    }

    func photo(for uri: String, size: DirectoryPhotoSize) async -> Data? {
        guard let entry = photoEntry(for: uri) else { return nil }
        return await store.photo(for: entry, size: size)
    }

    func photo(of entry: DirectoryEntry, size: DirectoryPhotoSize) async -> Data? {
        await store.photo(for: entry, size: size)
    }

    // MARK: Refreshing

    func refresh() async {
        await store.refresh()
        sync()
    }

    /// The event stream (re)connected: anything may have changed while it
    /// was down.
    func streamConnected() {
        Task { await refresh() }
    }

    func directoryChanged(version: String?) {
        Task {
            await store.directoryChanged(version: version)
            sync()
        }
    }

    // MARK: Your photo

    /// Replace the signed-in person's photo with `imageData` (any image the
    /// picker gives), scaled and compressed under the PBX's 5 MB limit.
    func uploadOwnPhoto(_ imageData: Data, backend: DirectoryPhotoUploading = PbxDirectoryBackend()) async throws {
        guard let jpeg = MessageImage.jpegForUpload(imageData) else { throw OwnPhotoError.unreadable }
        do {
            try await backend.uploadOwnPhoto(jpeg, contentType: "image/jpeg")
        } catch is PbxApiClient.RouteUnavailable {
            photoRouteMissing = true
            throw OwnPhotoError.unavailable
        }
        await ownPhotoChanged()
    }

    func removeOwnPhoto(backend: DirectoryPhotoUploading = PbxDirectoryBackend()) async throws {
        do {
            try await backend.removeOwnPhoto()
        } catch is PbxApiClient.RouteUnavailable {
            photoRouteMissing = true
            throw OwnPhotoError.unavailable
        }
        await ownPhotoChanged()
    }

    private func ownPhotoChanged() async {
        if let id = UserDefaults.standard.string(forKey: AccountSettings.Key.extensionId) {
            store.forgetPhotos(of: id)
        }
        await refresh()
        photoGeneration += 1
    }

    // MARK: Sign-out

    func reset() {
        store.reset()
        photoRouteMissing = false
        entries = []
        isAvailable = true
    }
}

enum OwnPhotoError: LocalizedError, Equatable {
    case unreadable
    case unavailable

    var errorDescription: String? {
        switch self {
        case .unreadable: return String(localized: "That photo can't be used. Try another one.")
        case .unavailable: return String(localized: "Your phone system doesn't support photos yet.")
        }
    }
}

// MARK: - The PBX

/// The signed-in person's own photo: PUT/DELETE `/me/photo`.
protocol DirectoryPhotoUploading {
    func uploadOwnPhoto(_ data: Data, contentType: String) async throws
    func removeOwnPhoto() async throws
}

/// The directory routes with the stored JWT, through `PbxSession` (which
/// logs in again once on a 401).
final class PbxDirectoryBackend: DirectoryBackend, DirectoryPhotoUploading, @unchecked Sendable {
    private func withClient<T>(_ operation: @escaping (PbxApiClient, String) async throws -> T) async throws -> T {
        let apiUrl = AccountSettings.load().apiUrl
        guard !apiUrl.isEmpty, KeychainStore.get(KeychainStore.jwtKey) != nil else {
            throw PbxSessionError.notSignedIn
        }
        let client = PbxApiClient(baseUrl: apiUrl)
        return try await PbxSession.shared.authorized { jwt in try await operation(client, jwt) }
    }

    func fetchDirectory(ifNoneMatch: String?) async throws -> DirectoryFetch {
        try await withClient { try await $0.directory(jwt: $1, ifNoneMatch: ifNoneMatch) }
    }

    func fetchPhoto(path: String, size: DirectoryPhotoSize, ifNoneMatch: String?) async throws -> DirectoryPhotoFetch {
        try await withClient {
            try await $0.directoryPhoto(jwt: $1, path: path, size: size, ifNoneMatch: ifNoneMatch)
        }
    }

    func uploadOwnPhoto(_ data: Data, contentType: String) async throws {
        try await withClient { try await $0.uploadMyPhoto(jwt: $1, data: data, contentType: contentType) }
    }

    func removeOwnPhoto() async throws {
        try await withClient { try await $0.deleteMyPhoto(jwt: $1) }
    }
}

// MARK: - On disk

/// The directory's files, sealed like call history (`SealedFile`): names,
/// titles and photos of the company's people are kept as ciphertext under
/// the at-rest key. A save deferred for want of the key is just dropped:
/// this is a cache, refetched on the next launch.
final class SealedDirectoryPersistence: DirectoryPersistence, @unchecked Sendable {
    let folder: URL
    private let vault: AtRestVault?

    init(folder: URL, vault: AtRestVault?) {
        self.folder = folder
        self.vault = vault
    }

    static func standard() -> SealedDirectoryPersistence? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return SealedDirectoryPersistence(folder: base.appendingPathComponent("directory", isDirectory: true),
                                          vault: .shared)
    }

    private func file(_ name: String) -> SealedFile? {
        guard DirectoryStore.isSafeName(name) else { return nil }
        return SealedFile(url: folder.appendingPathComponent(name), context: "store:directory/\(name)", vault: vault)
    }

    func load(_ name: String) -> Data? {
        guard let file = file(name), case .data(let data, _) = file.load() else { return nil }
        return data
    }

    /// Only before first unlock: a lost key is not coming back, so the
    /// store starts empty rather than retry on every lookup.
    var isLocked: Bool {
        guard let vault, vault.status == .keyUnavailable else { return false }
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent(DirectoryStore.snapshotFileName).path)
    }

    func save(_ data: Data, as name: String) {
        guard let file = file(name) else { return }
        // A copy that no longer opens (its key is gone) is in the way of the
        // fresh one: it is only a cache, so it goes.
        if file.save(data) == .refused {
            try? FileManager.default.removeItem(at: file.url)
            file.save(data)
        }
    }

    func remove(_ name: String) {
        guard let file = file(name) else { return }
        try? FileManager.default.removeItem(at: file.url)
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: folder)
    }
}

// MARK: - Names on screen

extension ActiveCall {
    /// An unknown caller has a generic silhouette, never a contact photo or
    /// initials inferred from a translated placeholder.
    var avatarName: String {
        if direction == .inbound, IncomingCaller(remoteUri, name: remoteName).isWithheld { return "" }
        return shownName
    }

    /// The name the call screen shows: the call's own (from the push or the
    /// INVITE), else a personal contact's, else the company directory's,
    /// else the number.
    var shownName: String {
        if let caller = displayParty {
            guard let number = caller.number else { return caller.title }
            return CallerNames.shared.resolve(uri: number, current: caller.name, lineID: lineID) ?? caller.formattedTitle
        }
        if let name = remoteName, !name.isEmpty { return name }
        return CallerNames.shared.resolve(uri: remoteUri, current: nil, lineID: lineID) ?? remoteUri
    }
}

extension CallRecord {
    var avatarName: String {
        incomingCaller?.isWithheld == true ? "" : (shownName ?? "")
    }

    /// The name History shows: the one recorded with the call, else a
    /// personal contact's or the company directory's now.
    var shownName: String? {
        if let caller = displayParty {
            guard let number = caller.number else { return caller.title }
            return CallerNames.shared.resolve(uri: number, current: caller.name, lineID: lineID)
        }
        if let name = remoteName, !name.isEmpty { return name }
        return CallerNames.shared.resolve(uri: remoteUri, current: nil, lineID: lineID)
    }
}
