import AriaKit
import CryptoKit
import Foundation

/// Encryption at rest for what the app keeps about calls: recordings, call
/// history and the recordings index.
///
/// iOS already encrypts the file system with per-file Data Protection keys
/// tied to the passcode. This adds a second layer that Data Protection does
/// not give: a key held in the Keychain with `ThisDeviceOnly`, so a copy of
/// the app's files that leaves the phone (an iTunes or Finder backup, a
/// restore onto another device, a file-system extraction taken after first
/// unlock) is ciphertext without the Keychain item. Same threat model as the
/// desktop's `at_rest` module (aria #128), and the same file format.
///
/// Transcripts are not handled here: the core already seals them with its own
/// Keychain-held key (`CallTranscription.insightKey`).
///
/// The format, `ARIAENC1`: the 8-byte magic, a 7-byte random nonce prefix,
/// then 64 KiB chunks of AES-256-GCM. Each chunk's nonce is the prefix, a
/// 4-byte big-endian counter and a final-chunk flag byte, so reordering
/// chunks or cutting the file short fails authentication. The associated
/// data is the magic plus a context string (`recording:<file name>` or
/// `store:<name>`), so a file moved under another name does not open. A WAV
/// starts with `RIFF` and a JSON file with `[`, so readers tell sealed from
/// plain by the magic, which is what makes migration lazy and idempotent.
enum AtRestCrypto {
    static let magic = Data("ARIAENC1".utf8)
    static let noncePrefixLength = 7
    static let headerLength = 8 + noncePrefixLength
    static let chunkSize = 64 * 1024
    static let tagLength = 16

    enum Failure: Error, Equatable {
        /// Not an `ARIAENC1` file.
        case notSealed
        /// Wrong key, wrong context, or the bytes were changed or cut short.
        case authenticationFailed
        case randomFailed
    }

    static func isSealed(_ prefix: Data) -> Bool {
        prefix.count >= magic.count && prefix.prefix(magic.count) == magic
    }

    static func isSealed(fileAt url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: magic.count)) ?? Data()
        return isSealed(head)
    }

    private static func nonce(prefix: Data, counter: UInt32, last: Bool) throws -> AES.GCM.Nonce {
        var bytes = Data(prefix)
        withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
        bytes.append(last ? 1 : 0)
        return try AES.GCM.Nonce(data: bytes)
    }

    private static func associatedData(_ context: String) -> Data {
        magic + Data(context.utf8)
    }

    // MARK: Streams

    /// Seal what `read` yields (empty `Data` means the end) into `write`.
    static func sealStream(
        read: (Int) throws -> Data,
        write: (Data) throws -> Void,
        key: SymmetricKey,
        context: String
    ) throws {
        var prefix = Data(count: noncePrefixLength)
        let status = prefix.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, noncePrefixLength, $0.baseAddress!)
        }
        guard status == errSecSuccess else { throw Failure.randomFailed }
        try write(magic + prefix)
        let aad = associatedData(context)
        var current = try read(chunkSize)
        var counter: UInt32 = 0
        while true {
            let next = try read(chunkSize)
            let last = next.isEmpty
            let box = try AES.GCM.seal(
                current, using: key,
                nonce: nonce(prefix: prefix, counter: counter, last: last),
                authenticating: aad
            )
            try write(box.ciphertext + box.tag)
            if last { return }
            current = next
            counter += 1
        }
    }

    /// Open sealed bytes from `read` into `write`. Throws
    /// `authenticationFailed` on any change, including a cut at a chunk
    /// boundary.
    static func openStream(
        read: (Int) throws -> Data,
        write: (Data) throws -> Void,
        key: SymmetricKey,
        context: String
    ) throws {
        let header = try read(headerLength)
        guard isSealed(header) else { throw Failure.notSealed }
        guard header.count == headerLength else { throw Failure.authenticationFailed }
        let prefix = header.suffix(noncePrefixLength)
        let aad = associatedData(context)
        let size = chunkSize + tagLength
        var current = try read(size)
        var counter: UInt32 = 0
        while true {
            let next = try read(size)
            let last = next.isEmpty
            guard current.count >= tagLength else { throw Failure.authenticationFailed }
            do {
                let box = try AES.GCM.SealedBox(
                    nonce: nonce(prefix: Data(prefix), counter: counter, last: last),
                    ciphertext: current.dropLast(tagLength),
                    tag: current.suffix(tagLength)
                )
                try write(AES.GCM.open(box, using: key, authenticating: aad))
            } catch is CryptoKitError {
                throw Failure.authenticationFailed
            }
            if last { return }
            current = next
            counter += 1
        }
    }

    // MARK: In memory

    static func seal(_ plain: Data, key: SymmetricKey, context: String) throws -> Data {
        var offset = 0
        var out = Data()
        try sealStream(
            read: { count in
                let end = min(plain.count, offset + count)
                defer { offset = end }
                return plain.subdata(in: offset..<end)
            },
            write: { out.append($0) },
            key: key, context: context
        )
        return out
    }

    static func open(_ sealed: Data, key: SymmetricKey, context: String) throws -> Data {
        var offset = 0
        var out = Data()
        try openStream(
            read: { count in
                let end = min(sealed.count, offset + count)
                defer { offset = end }
                return sealed.subdata(in: offset..<end)
            },
            write: { out.append($0) },
            key: key, context: context
        )
        return out
    }

    // MARK: Files

    /// Seal `url` in place. Writes `<name>.enc-tmp`, opens it again and
    /// compares the SHA-256 with the original, then renames it over the
    /// original, so at every instant the plaintext or a verified sealed file
    /// exists. An already sealed file is left alone. The result keeps the
    /// first-unlock Data Protection class.
    static func sealInPlace(fileAt url: URL, key: SymmetricKey, context: String) throws {
        guard !isSealed(fileAt: url) else { return }
        let fileManager = FileManager.default
        let temp = url.appendingPathExtension("enc-tmp")
        try? fileManager.removeItem(at: temp)
        fileManager.createFile(atPath: temp.path, contents: nil,
                               attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        do {
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: temp)
            defer { try? output.close() }
            var original = SHA256()
            try sealStream(
                read: { count in
                    let chunk = try input.read(upToCount: count) ?? Data()
                    original.update(data: chunk)
                    return chunk
                },
                write: { try output.write(contentsOf: $0) },
                key: key, context: context
            )
            try output.synchronize()
            var check = SHA256()
            let verify = try FileHandle(forReadingFrom: temp)
            defer { try? verify.close() }
            try openStream(
                read: { try verify.read(upToCount: $0) ?? Data() },
                write: { check.update(data: $0) },
                key: key, context: context
            )
            guard Data(original.finalize()) == Data(check.finalize()) else { throw Failure.authenticationFailed }
        } catch {
            try? fileManager.removeItem(at: temp)
            throw error
        }
        _ = try fileManager.replaceItemAt(url, withItemAt: temp)
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }

    /// The plaintext of `url`, whether it is sealed or still plain.
    static func readPlain(fileAt url: URL, key: SymmetricKey?, context: String) throws -> Data {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard isSealed(data) else { return data }
        guard let key else { throw Failure.authenticationFailed }
        return try open(data, key: key, context: context)
    }

    /// Decrypt `url` into `destination` (an export the user asked for).
    static func exportPlain(fileAt url: URL, to destination: URL, key: SymmetricKey?, context: String) throws {
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: destination)
        fileManager.createFile(atPath: destination.path, contents: nil,
                               attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let head = try input.read(upToCount: magic.count) ?? Data()
        try input.seek(toOffset: 0)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        if isSealed(head) {
            guard let key else { throw Failure.authenticationFailed }
            do {
                try openStream(read: { try input.read(upToCount: $0) ?? Data() },
                               write: { try output.write(contentsOf: $0) }, key: key, context: context)
            } catch {
                try? fileManager.removeItem(at: destination)
                throw error
            }
        } else {
            while let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
        }
    }
}

// MARK: - The key

/// Where the vault keeps its key. The Keychain in the app; a dictionary in
/// tests.
protocol SecretStoring {
    func read(_ key: String) -> KeychainStore.ReadResult
    func write(_ value: String, forKey key: String) -> Bool
    func remove(_ key: String)
}

struct KeychainSecretStore: SecretStoring {
    func read(_ key: String) -> KeychainStore.ReadResult { KeychainStore.read(key) }
    func write(_ value: String, forKey key: String) -> Bool { KeychainStore.set(value, forKey: key) }
    func remove(_ key: String) { KeychainStore.remove(key) }
}

/// The 256-bit key behind `AtRestCrypto`: random, in the Keychain
/// (`AfterFirstUnlockThisDeviceOnly`, so a call that ends on a locked phone is
/// still written), and created once.
///
/// A marker in `UserDefaults` records that a key was ever created. An empty
/// Keychain with the marker set means the key is lost (a restore onto another
/// phone, or a deleted item): no new key is made behind the user's back,
/// because that would orphan everything the old one sealed. Settings offers
/// "Start fresh", which sets the unreadable data aside and makes a new key.
/// A Keychain that cannot be read right now (before first unlock) is a
/// separate state from loss, and fixes itself.
final class AtRestVault {
    enum Status: Equatable {
        case ready
        case keyLost
        case keyUnavailable
    }

    static let shared = AtRestVault(secrets: KeychainSecretStore(), defaults: .standard)

    static let keychainKey = "atRestKey"
    static let markerKey = "atRestKeyCreated"

    private let secrets: SecretStoring
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cached: SymmetricKey?
    private var lastStatus: Status = .ready

    init(secrets: SecretStoring, defaults: UserDefaults) {
        self.secrets = secrets
        self.defaults = defaults
    }

    /// The key, or nil with `status` saying why not.
    func key() -> SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        switch secrets.read(Self.keychainKey) {
        case .value(let encoded):
            if let data = Data(base64Encoded: encoded), data.count == 32 {
                let key = SymmetricKey(data: data)
                cached = key
                defaults.set(true, forKey: Self.markerKey)
                lastStatus = .ready
                return key
            }
            // A damaged item is as good as lost: never overwrite it.
            lastStatus = .keyLost
            return nil
        case .unavailable:
            lastStatus = .keyUnavailable
            return nil
        case .notFound:
            if defaults.bool(forKey: Self.markerKey) {
                lastStatus = .keyLost
                return nil
            }
            return createLocked()
        }
    }

    var status: Status {
        _ = key()
        lock.lock()
        defer { lock.unlock() }
        return lastStatus
    }

    /// Make a new key after a loss. The caller must first have set aside
    /// everything the old key sealed (`AtRestRecovery`).
    @discardableResult
    func replaceLostKey() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard lastStatus == .keyLost else { return false }
        secrets.remove(Self.keychainKey)
        defaults.removeObject(forKey: Self.markerKey)
        return createLocked() != nil
    }

    private func createLocked() -> SymmetricKey? {
        let key = SymmetricKey(size: .bits256)
        let encoded = key.withUnsafeBytes { Data($0).base64EncodedString() }
        guard secrets.write(encoded, forKey: Self.keychainKey) else {
            lastStatus = .keyUnavailable
            return nil
        }
        defaults.set(true, forKey: Self.markerKey)
        cached = key
        lastStatus = .ready
        return key
    }
}

// MARK: - Sealed small files

/// A small JSON file (call history, the recordings index) that is sealed
/// whenever encryption at rest applies (there is a vault) and read either
/// way, so data from a build without encryption migrates on its next save.
///
/// Fail closed, both ways:
/// - With a vault, plaintext is never written. No key (before first unlock, or
///   lost) means the save is deferred and the caller keeps the data in memory
///   until the key returns.
/// - A file that is already sealed is never overwritten unless it opens. One
///   that fails authentication with the key in hand is moved aside, never
///   deleted, on load (the same as the desktop, on a definite failure only);
///   one that cannot be read for any other reason (I/O, key not there) is left
///   exactly as it is.
struct SealedFile {
    let url: URL
    let context: String
    let vault: AtRestVault?

    enum Loaded {
        case missing
        case data(Data, wasPlain: Bool)
        /// There, and not readable right now (no key, or an I/O error). Left
        /// alone; try again later.
        case locked
    }

    enum DeferReason: Equatable {
        /// The Keychain cannot be read yet (before first unlock).
        case keyUnavailable
        /// The key is gone; Settings offers Start fresh.
        case keyLost
    }

    enum SaveOutcome: Equatable {
        case saved
        /// Nothing written: encryption applies and there is no key. Keep the
        /// data and save again when the key returns.
        case deferred(DeferReason)
        /// Nothing written: the file already there is sealed (or unreadable)
        /// and could not be opened, so replacing it would destroy it.
        case refused
        /// The write itself failed.
        case failed
    }

    func load() -> Loaded {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        // Exists but cannot be read: transient, so leave it alone.
        guard let raw = try? Data(contentsOf: url) else { return .locked }
        guard AtRestCrypto.isSealed(raw) else { return .data(raw, wasPlain: true) }
        guard let key = vault?.key() else { return .locked }
        do {
            return .data(try AtRestCrypto.open(raw, key: key, context: context), wasPlain: false)
        } catch {
            // Authentication failed with the right key in hand: the bytes are
            // damaged or belong elsewhere. Keep them, and start clean.
            setAside(stamp: String(Int(Date().timeIntervalSince1970)) + "-" + String(UUID().uuidString.prefix(6)))
            AppLog.shared.log("atrest", "Could not open \(url.lastPathComponent); it was set aside")
            return .missing
        }
    }

    /// Write `plain`, sealed. See the type's note for what is refused.
    @discardableResult
    func save(_ plain: Data) -> SaveOutcome {
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var payload = plain
        var key: SymmetricKey?
        if let vault {
            guard let available = vault.key() else {
                return .deferred(vault.status == .keyLost ? .keyLost : .keyUnavailable)
            }
            key = available
            guard let sealed = try? AtRestCrypto.seal(plain, key: available, context: context) else { return .failed }
            payload = sealed
        }
        guard canReplaceExisting(key: key) else { return .refused }
        do {
            try payload.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return .saved
        } catch {
            return .failed
        }
    }

    /// Whether whatever is at `url` may be replaced: nothing there, a plain
    /// file (migration), or a sealed file that opens with `key`.
    private func canReplaceExisting(key: SymmetricKey?) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        guard let raw = try? Data(contentsOf: url) else { return false }
        guard AtRestCrypto.isSealed(raw) else { return true }
        guard let key else { return false }
        return (try? AtRestCrypto.open(raw, key: key, context: context)) != nil
    }

    /// Move the file aside (never deleted) so a new key can start clean.
    func setAside(stamp: String, evenIfPlain: Bool = false) {
        guard evenIfPlain || AtRestCrypto.isSealed(fileAt: url) else { return }
        let aside = url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".unreadable-" + stamp)
        try? FileManager.default.moveItem(at: url, to: aside)
    }
}

// MARK: - Recovery

/// What Settings offers when the key behind the sealed data is gone (a
/// restore onto another phone, a deleted Keychain item): the sealed files are
/// set aside, never deleted, and a new key starts clean.
@MainActor
enum AtRestRecovery {
    static func startFresh(vault: AtRestVault = .shared) {
        guard vault.status == .keyLost else { return }
        CallHistoryStore.shared.setAsideUnreadable()
        RecordingsStore.shared.setAsideUnreadable()
        // A cache the PBX can give again: dropped rather than set aside.
        CompanyDirectory.shared.reset()
        vault.replaceLostKey()
    }
}
