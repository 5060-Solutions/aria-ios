import Foundation

/// Where a `DirectoryStore` asks the PBX: the signed-in account's session,
/// which handles the JWT and its renewal.
public protocol DirectoryBackend: AnyObject, Sendable {
    func fetchDirectory(ifNoneMatch: String?) async throws -> DirectoryFetch
    func fetchPhoto(path: String, size: DirectoryPhotoSize, ifNoneMatch: String?) async throws -> DirectoryPhotoFetch
}

/// Where a `DirectoryStore` keeps its copy between launches: small named
/// blobs. The iPhone seals them (encryption at rest); the watch keeps them
/// under file protection.
public protocol DirectoryPersistence: Sendable {
    func load(_ name: String) -> Data?
    func save(_ data: Data, as name: String)
    func remove(_ name: String)
    func removeAll()
    /// Whether a stored copy exists that cannot be read yet (before first
    /// unlock): the store then tries again on its next use.
    var isLocked: Bool { get }
}

extension DirectoryPersistence {
    public var isLocked: Bool { false }
}

/// Plain files in one folder, protected until first unlock. The watch's
/// persistence; tests use it with a temporary folder.
public final class FileDirectoryPersistence: DirectoryPersistence, @unchecked Sendable {
    public let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    private func file(_ name: String) -> URL? {
        guard DirectoryStore.isSafeName(name) else { return nil }
        return folder.appendingPathComponent(name)
    }

    public func load(_ name: String) -> Data? {
        file(name).flatMap { try? Data(contentsOf: $0) }
    }

    public func save(_ data: Data, as name: String) {
        guard let url = file(name) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #if os(macOS)
        try? data.write(to: url, options: [.atomic])
        #else
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #endif
    }

    public func remove(_ name: String) {
        if let url = file(name) { try? FileManager.default.removeItem(at: url) }
    }

    public func removeAll() {
        try? FileManager.default.removeItem(at: folder)
    }
}

/// The company directory of the signed-in account, in memory and on disk,
/// and its photos.
///
/// Lookups (`entry(for:)`) are synchronous and thread-safe, so CallKit can
/// name a caller while a push is being reported. `refresh()` asks the PBX
/// with the ETag of the copy held, so an unchanged directory costs a 304.
/// A PBX without the route (404/405) leaves the directory empty and
/// `isAvailable` false, which hides every directory surface.
public final class DirectoryStore: @unchecked Sendable {
    /// What is kept on disk. `scope` names the account it belongs to, so a
    /// copy from another account is never shown.
    struct Snapshot: Codable, Equatable {
        let scope: String
        let etag: String?
        let listing: DirectoryListing
    }

    struct CachedPhoto: Codable, Equatable {
        /// The entry's `photo.etag` when this copy was fetched.
        let sourceEtag: String
        /// The HTTP ETag of this size, for `If-None-Match`.
        let etag: String?
        let data: Data
    }

    static let snapshotName = snapshotFileName
    public static let snapshotFileName = "directory.json"

    private let scope: @Sendable () -> String?
    private let backend: DirectoryBackend?
    private let persistence: DirectoryPersistence?
    private let lock = NSLock()

    private var loadedScope: String?
    private var snapshot: Snapshot?
    private var index = DirectoryIndex([])
    private var unavailable = false
    private var photos: [String: CachedPhoto] = [:]
    private var refreshTask: Task<Void, Never>?
    private var photoTasks: [String: (token: UUID, task: Task<Data?, Never>)] = [:]
    private var refreshToken: UUID?
    /// Bumped by `reset()`: work begun before it writes nothing after it.
    private var generation = 0
    private var changeHandler: (@Sendable () -> Void)?

    /// Called after the entries or availability change, on any thread.
    public var onChange: (@Sendable () -> Void)? {
        get { locked { changeHandler } }
        set { locked { changeHandler = newValue } }
    }

    /// - scope: the signed-in account (API and tenant), nil when signed out.
    public init(scope: @escaping @Sendable () -> String?, backend: DirectoryBackend?,
                persistence: DirectoryPersistence?) {
        self.scope = scope
        self.backend = backend
        self.persistence = persistence
    }

    // MARK: Reading

    public var entries: [DirectoryEntry] {
        loadIfNeeded()
        return locked { index.entries }
    }

    /// False once the PBX said it has no directory (404/405).
    public var isAvailable: Bool {
        locked { !unavailable }
    }

    /// The version of the copy held.
    public var version: String? {
        loadIfNeeded()
        return locked { snapshot?.listing.version }
    }

    /// The entry a number or SIP URI belongs to.
    public func entry(for uri: String) -> DirectoryEntry? {
        loadIfNeeded()
        return locked { index.entry(for: uri) }
    }

    public func entry(id: String) -> DirectoryEntry? {
        loadIfNeeded()
        return locked { index.entries.first { $0.extensionId == id } }
    }

    public func suggestions(forDigits digits: String, limit: Int = 3) -> [DirectoryEntry] {
        loadIfNeeded()
        return locked { index.suggestions(forDigits: digits, limit: limit) }
    }

    /// The disk copy, read once per account on first use.
    private func loadIfNeeded() {
        guard let current = scope() else {
            clearMemoryIfScoped()
            return
        }
        let needsLoad = locked { loadedScope != current }
        guard needsLoad else { return }
        let raw = persistence?.load(Self.snapshotName)
        // Not readable yet: leave it for the next lookup rather than start
        // this account empty for the rest of the launch.
        if raw == nil, persistence?.isLocked == true { return }
        let stored = raw.flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
        let changed: Bool = locked {
            guard loadedScope != current else { return false }
            loadedScope = current
            photos = [:]
            unavailable = false
            if let stored, stored.scope == current {
                snapshot = stored
                index = DirectoryIndex(stored.listing.people)
            } else {
                snapshot = nil
                index = DirectoryIndex([])
            }
            return true
        }
        if changed { onChange?() }
    }

    private func clearMemoryIfScoped() {
        let had: Bool = locked {
            guard loadedScope != nil || snapshot != nil else { return false }
            loadedScope = nil
            snapshot = nil
            index = DirectoryIndex([])
            photos = [:]
            unavailable = false
            return true
        }
        if had { onChange?() }
    }

    // MARK: Refreshing

    /// Ask the PBX for the directory. Calls made while one is under way join
    /// it.
    public func refresh() async {
        let task: Task<Void, Never> = locked {
            if let running = refreshTask { return running }
            let token = UUID()
            // The task clears its own slot as it ends, so a call that comes
            // after never joins a refresh that has already finished.
            let task = Task {
                await self.performRefresh()
                self.locked {
                    if self.refreshToken == token {
                        self.refreshTask = nil
                        self.refreshToken = nil
                    }
                }
            }
            refreshTask = task
            refreshToken = token
            return task
        }
        await task.value
    }

    /// Whether work begun at `generation` may still write.
    private func isCurrent(_ started: Int) -> Bool {
        locked { generation == started }
    }

    /// The event stream said the directory changed: refetch unless the copy
    /// held is already that version. A change announced during a refresh
    /// gets one of its own once that one ends.
    public func directoryChanged(version: String?) async {
        if let running = locked({ refreshTask }) { await running.value }
        if let version, version == self.version { return }
        await refresh()
    }

    private func performRefresh() async {
        guard let backend, let startScope = scope() else { return }
        let startGeneration = locked { generation }
        loadIfNeeded()
        let etag: String? = locked {
            snapshot.map { $0.etag ?? "\"\($0.listing.version)\"" }
        }
        let fetched: DirectoryFetch
        do {
            fetched = try await backend.fetchDirectory(ifNoneMatch: etag)
        } catch {
            // Offline, a 5xx, a refused session: keep the copy held.
            return
        }
        // Signed out or switched account meanwhile: this answer is not theirs.
        guard scope() == startScope, isCurrent(startGeneration) else { return }
        switch fetched {
        case .updated(let listing, let newEtag):
            let next = Snapshot(scope: startScope, etag: newEtag, listing: listing)
            let (changed, stale): (Bool, [String]) = locked {
                let before = snapshot
                loadedScope = startScope
                snapshot = next
                index = DirectoryIndex(listing.people)
                let wasUnavailable = unavailable
                unavailable = false
                let stale = Self.stalePhotos(before: before?.listing.people ?? [], after: listing.people)
                for key in photos.keys where stale.contains(where: { key.hasPrefix($0 + "-") }) {
                    photos[key] = nil
                }
                return (before?.listing != listing || wasUnavailable, stale)
            }
            if let data = try? JSONEncoder().encode(next), isCurrent(startGeneration) {
                persistence?.save(data, as: Self.snapshotName)
            }
            for id in stale {
                for size in DirectoryPhotoSize.allCases { persistence?.remove(Self.photoName(id, size)) }
            }
            if changed { onChange?() }
        case .notModified:
            let changed: Bool = locked {
                defer { unavailable = false }
                return unavailable
            }
            if changed { onChange?() }
        case .unavailable:
            let changed: Bool = locked {
                let had = !index.entries.isEmpty || !unavailable
                unavailable = true
                snapshot = nil
                index = DirectoryIndex([])
                photos = [:]
                return had
            }
            persistence?.removeAll()
            if changed { onChange?() }
        }
    }

    /// Ids whose photo went away or changed.
    private static func stalePhotos(before: [DirectoryEntry], after: [DirectoryEntry]) -> [String] {
        let now = Dictionary(after.map { ($0.extensionId, $0.photo?.etag) }, uniquingKeysWith: { first, _ in first })
        return before.compactMap { entry in
            guard let old = entry.photo?.etag else { return nil }
            return now[entry.extensionId].flatMap { $0 } == old ? nil : entry.extensionId
        }
    }

    // MARK: Photos

    static func photoName(_ id: String, _ size: DirectoryPhotoSize) -> String {
        "photo-\(id)-\(size.rawValue)"
    }

    /// File and cache names: the ids are UUIDs, never a path.
    public static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 128 && name.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)
        } && !name.hasPrefix(".")
    }

    /// The photo already held for `entry` at `size`, if it is the current
    /// one. No network.
    public func cachedPhoto(for entry: DirectoryEntry, size: DirectoryPhotoSize) -> Data? {
        guard let photo = entry.photo else { return nil }
        let key = Self.photoName(entry.extensionId, size)
        if let cached = locked({ photos[key] }), cached.sourceEtag == photo.etag { return cached.data }
        guard Self.isSafeName(key), let stored = diskPhoto(key), stored.sourceEtag == photo.etag else { return nil }
        locked { photos[key] = stored }
        return stored.data
    }

    private func diskPhoto(_ key: String) -> CachedPhoto? {
        persistence?.load(key).flatMap { try? JSONDecoder().decode(CachedPhoto.self, from: $0) }
    }

    /// `entry`'s photo at `size`: the cached copy when its ETag is current,
    /// else fetched (conditionally, when an older copy is held). Nil when the
    /// entry has no photo or it cannot be had.
    public func photo(for entry: DirectoryEntry, size: DirectoryPhotoSize) async -> Data? {
        guard let photo = entry.photo else { return nil }
        if let cached = cachedPhoto(for: entry, size: size) { return cached }
        let key = Self.photoName(entry.extensionId, size)
        guard Self.isSafeName(key), let backend, let startScope = scope() else { return nil }
        let task: Task<Data?, Never> = locked {
            if let running = photoTasks[key] { return running.task }
            let token = UUID()
            let startGeneration = generation
            let task = Task { () -> Data? in
                defer {
                    self.locked {
                        if self.photoTasks[key]?.token == token { self.photoTasks[key] = nil }
                    }
                }
                let older = self.locked({ self.photos[key] }) ?? self.diskPhoto(key)
                let result: DirectoryPhotoFetch
                do {
                    result = try await backend.fetchPhoto(path: photo.url, size: size, ifNoneMatch: older?.etag)
                } catch {
                    return nil
                }
                guard self.scope() == startScope, self.isCurrent(startGeneration) else { return nil }
                let fresh: CachedPhoto
                switch result {
                case .image(let data, let etag):
                    fresh = CachedPhoto(sourceEtag: photo.etag, etag: etag, data: data)
                case .notModified:
                    guard let older else { return nil }
                    fresh = CachedPhoto(sourceEtag: photo.etag, etag: older.etag, data: older.data)
                case .missing:
                    self.locked { self.photos[key] = nil }
                    self.persistence?.remove(key)
                    return nil
                }
                self.locked { self.photos[key] = fresh }
                if let encoded = try? JSONEncoder().encode(fresh), self.isCurrent(startGeneration) {
                    self.persistence?.save(encoded, as: key)
                }
                return fresh.data
            }
            photoTasks[key] = (token, task)
            return task
        }
        return await task.value
    }

    /// Forget one entry's photos (after the person changed their own).
    public func forgetPhotos(of id: String) {
        locked {
            for size in DirectoryPhotoSize.allCases { photos[Self.photoName(id, size)] = nil }
        }
        for size in DirectoryPhotoSize.allCases { persistence?.remove(Self.photoName(id, size)) }
    }

    // MARK: Sign-out

    /// Forget everything, on disk too.
    public func reset() {
        locked {
            generation += 1
            refreshTask = nil
            refreshToken = nil
            photoTasks = [:]
            loadedScope = nil
            snapshot = nil
            index = DirectoryIndex([])
            photos = [:]
            unavailable = false
        }
        persistence?.removeAll()
        onChange?()
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
