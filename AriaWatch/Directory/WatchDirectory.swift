import AriaKit
import Foundation
import Observation

/// `DirectoryBackend` over the watch's own PBX session (its device token),
/// the way every other watch screen asks the PBX.
final class WatchDirectoryBackend: DirectoryBackend, @unchecked Sendable {
    private let pbx: WatchPBX

    init(pbx: WatchPBX) {
        self.pbx = pbx
    }

    func fetchDirectory(ifNoneMatch: String?) async throws -> DirectoryFetch {
        try await pbx.directory(ifNoneMatch: ifNoneMatch)
    }

    func fetchPhoto(path: String, size: DirectoryPhotoSize, ifNoneMatch: String?) async throws -> DirectoryPhotoFetch {
        try await pbx.directoryPhoto(path: path, size: size, ifNoneMatch: ifNoneMatch)
    }
}

/// The company directory on the watch: names (and 96 px photos) for
/// Recents and the keypad. Fetched with the watch's own session when Home
/// shows and when the app comes back to the foreground; a 304 when nothing
/// changed. Kept on disk under file protection, removed on sign-out.
@MainActor @Observable
final class WatchDirectory {
    /// Where the copy is kept; `WatchAccountStore.wipe()` removes it.
    nonisolated static var folder: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("directory", isDirectory: true)
    }

    private(set) var entries: [DirectoryEntry] = []
    @ObservationIgnored let store: DirectoryStore

    init(pbx: WatchPBX, scope: @escaping @Sendable () -> String?,
         persistence: DirectoryPersistence? = FileDirectoryPersistence(folder: WatchDirectory.folder)) {
        store = DirectoryStore(scope: scope, backend: WatchDirectoryBackend(pbx: pbx), persistence: persistence)
        entries = store.entries
    }

    func refresh() async {
        await store.refresh()
        entries = store.entries
    }

    /// The directory's name for a number or SIP URI.
    func name(for number: String) -> String? {
        _ = entries
        return store.entry(for: number)?.displayName
    }

    func entry(for number: String) -> DirectoryEntry? {
        _ = entries
        return store.entry(for: number)
    }

    /// Who the digits typed so far may be: for the keypad.
    func suggestions(forDigits digits: String) -> [DirectoryEntry] {
        _ = entries
        return store.suggestions(forDigits: digits, limit: 2)
    }

    /// The 96 px photo, from the cache or the PBX.
    func photo(for entry: DirectoryEntry) async -> Data? {
        await store.photo(for: entry, size: .small)
    }

    func cachedPhoto(for entry: DirectoryEntry) -> Data? {
        store.cachedPhoto(for: entry, size: .small)
    }
}
