import AriaKit
import CryptoKit
import XCTest
@testable import AriaSoftphone

/// A Keychain stand-in the test can empty, lock or damage.
final class MemorySecrets: SecretStoring {
    var items: [String: String] = [:]
    var unavailable = false
    var failWrites = false

    func read(_ key: String) -> KeychainStore.ReadResult {
        if unavailable { return .unavailable(errSecInteractionNotAllowed) }
        return items[key].map { .value($0) } ?? .notFound
    }

    func write(_ value: String, forKey key: String) -> Bool {
        guard !failWrites else { return false }
        items[key] = value
        return true
    }

    func remove(_ key: String) { items[key] = nil }
}

final class AtRestTests: XCTestCase {
    private var directory: URL!
    private var suite: String!
    private var defaults: UserDefaults!
    private var secrets: MemorySecrets!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("atrest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suite = "atrest-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        secrets = MemorySecrets()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func vault() -> AtRestVault { AtRestVault(secrets: secrets, defaults: defaults) }
    private let key = SymmetricKey(size: .bits256)

    private func sample(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    }

    // MARK: Format

    func testRoundTripsAcrossChunkBoundaries() throws {
        let chunk = AtRestCrypto.chunkSize
        for size in [0, 1, chunk - 1, chunk, chunk + 1, chunk * 3, chunk * 3 + 5] {
            let plain = sample(size)
            let sealed = try AtRestCrypto.seal(plain, key: key, context: "store:x")
            XCTAssertTrue(AtRestCrypto.isSealed(sealed))
            XCTAssertEqual(try AtRestCrypto.open(sealed, key: key, context: "store:x"), plain, "size \(size)")
        }
    }

    func testWrongKeyOrContextDoesNotOpen() throws {
        let sealed = try AtRestCrypto.seal(sample(100), key: key, context: "store:a")
        XCTAssertThrowsError(try AtRestCrypto.open(sealed, key: SymmetricKey(size: .bits256), context: "store:a"))
        XCTAssertThrowsError(try AtRestCrypto.open(sealed, key: key, context: "store:b"))
    }

    func testChangedBytesAreDetected() throws {
        var sealed = try AtRestCrypto.seal(sample(1000), key: key, context: "c")
        sealed[sealed.count - 20] ^= 1
        XCTAssertThrowsError(try AtRestCrypto.open(sealed, key: key, context: "c")) {
            XCTAssertEqual($0 as? AtRestCrypto.Failure, .authenticationFailed)
        }
    }

    func testACutAtAChunkBoundaryIsDetected() throws {
        let chunk = AtRestCrypto.chunkSize
        let sealed = try AtRestCrypto.seal(sample(chunk * 3), key: key, context: "c")
        let encryptedChunk = chunk + AtRestCrypto.tagLength
        // Drop the last chunk: the one before it is not flagged as final.
        let cut = sealed.prefix(sealed.count - encryptedChunk)
        XCTAssertThrowsError(try AtRestCrypto.open(Data(cut), key: key, context: "c"))
    }

    func testReorderedChunksAreDetected() throws {
        let chunk = AtRestCrypto.chunkSize
        let sealed = try AtRestCrypto.seal(sample(chunk * 3), key: key, context: "c")
        let size = chunk + AtRestCrypto.tagLength
        let header = sealed.prefix(AtRestCrypto.headerLength)
        let body = sealed.dropFirst(AtRestCrypto.headerLength)
        let one = body.prefix(size)
        let two = body.dropFirst(size).prefix(size)
        let three = body.dropFirst(size * 2)
        let swapped = Data(header) + two + one + three
        XCTAssertThrowsError(try AtRestCrypto.open(swapped, key: key, context: "c"))
    }

    func testPlainBytesAreNotMistakenForSealed() {
        XCTAssertFalse(AtRestCrypto.isSealed(Data("RIFF....WAVE".utf8)))
        XCTAssertFalse(AtRestCrypto.isSealed(Data("[{\"id\":1}]".utf8)))
        XCTAssertThrowsError(try AtRestCrypto.open(Data("RIFFxxxx".utf8), key: key, context: "c")) {
            XCTAssertEqual($0 as? AtRestCrypto.Failure, .notSealed)
        }
    }

    // MARK: Files

    func testSealInPlaceReplacesThePlaintextAndIsIdempotent() throws {
        let url = directory.appendingPathComponent("call.wav")
        let plain = Data("RIFF".utf8) + sample(200_000)
        try plain.write(to: url)

        try AtRestCrypto.sealInPlace(fileAt: url, key: key, context: "recording:call.wav")
        let onDisk = try Data(contentsOf: url)
        XCTAssertTrue(AtRestCrypto.isSealed(onDisk))
        XCTAssertFalse(onDisk.contains(Data("RIFF".utf8) + sample(64)), "plaintext still on disk")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + ".enc-tmp"))
        XCTAssertEqual(try AtRestCrypto.readPlain(fileAt: url, key: key, context: "recording:call.wav"), plain)

        try AtRestCrypto.sealInPlace(fileAt: url, key: key, context: "recording:call.wav")
        XCTAssertEqual(try Data(contentsOf: url), onDisk, "sealing twice changed the file")
    }

    func testAFileMovedUnderAnotherNameDoesNotOpen() throws {
        let url = directory.appendingPathComponent("a.wav")
        try Data("RIFF".utf8).write(to: url)
        try AtRestCrypto.sealInPlace(fileAt: url, key: key, context: "recording:a.wav")
        XCTAssertThrowsError(try AtRestCrypto.readPlain(fileAt: url, key: key, context: "recording:b.wav"))
    }

    func testExportWritesPlaintextOnlyToTheDestination() throws {
        let url = directory.appendingPathComponent("a.wav")
        let plain = Data("RIFF".utf8) + sample(70_000)
        try plain.write(to: url)
        try AtRestCrypto.sealInPlace(fileAt: url, key: key, context: "recording:a.wav")
        let out = directory.appendingPathComponent("export.wav")
        try AtRestCrypto.exportPlain(fileAt: url, to: out, key: key, context: "recording:a.wav")
        XCTAssertEqual(try Data(contentsOf: out), plain)
        XCTAssertThrowsError(try AtRestCrypto.exportPlain(fileAt: url, to: directory.appendingPathComponent("bad.wav"),
                                                          key: SymmetricKey(size: .bits256), context: "recording:a.wav"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("bad.wav").path))
    }

    // MARK: The key

    func testTheKeyIsCreatedOnceAndStable() throws {
        let first = try XCTUnwrap(vault().key())
        let second = try XCTUnwrap(vault().key())
        XCTAssertEqual(first.withUnsafeBytes { Data($0) }, second.withUnsafeBytes { Data($0) })
        XCTAssertEqual(secrets.items.count, 1)
    }

    func testALostKeyIsNeverRegenerated() throws {
        XCTAssertNotNil(vault().key())
        secrets.items.removeAll()
        let other = vault()
        XCTAssertNil(other.key())
        XCTAssertEqual(other.status, .keyLost)
        XCTAssertTrue(secrets.items.isEmpty, "a new key was made behind the user's back")
    }

    func testAnUnreadableKeychainIsNotLoss() throws {
        XCTAssertNotNil(vault().key())
        secrets.unavailable = true
        let locked = vault()
        XCTAssertNil(locked.key())
        XCTAssertEqual(locked.status, .keyUnavailable)
        secrets.unavailable = false
        XCTAssertNotNil(locked.key())
        XCTAssertEqual(locked.status, .ready)
    }

    func testADamagedKeyCountsAsLostAndIsNotOverwritten() {
        secrets.items[AtRestVault.keychainKey] = "not base64 of 32 bytes"
        let v = vault()
        XCTAssertNil(v.key())
        XCTAssertEqual(v.status, .keyLost)
        XCTAssertEqual(secrets.items[AtRestVault.keychainKey], "not base64 of 32 bytes")
    }

    func testReplacingALostKeyMakesANewOne() throws {
        XCTAssertNotNil(vault().key())
        secrets.items.removeAll()
        let v = vault()
        XCTAssertNil(v.key())
        XCTAssertTrue(v.replaceLostKey())
        XCTAssertNotNil(v.key())
        XCTAssertEqual(v.status, .ready)
    }

    func testNothingIsReplacedWhenTheKeyIsFine() {
        let v = vault()
        XCTAssertNotNil(v.key())
        XCTAssertFalse(v.replaceLostKey())
    }

    func testAKeychainThatCannotBeWrittenYieldsNoKey() {
        secrets.failWrites = true
        let v = vault()
        XCTAssertNil(v.key())
        XCTAssertEqual(v.status, .keyUnavailable)
    }

    // MARK: Sealed small files

    func testSealedFileMigratesPlainJSONOnSave() throws {
        let url = directory.appendingPathComponent("h.json")
        try Data("[1]".utf8).write(to: url)
        let file = SealedFile(url: url, context: "store:h", vault: vault())
        guard case .data(let data, let wasPlain) = file.load() else { return XCTFail("not loaded") }
        XCTAssertEqual(data, Data("[1]".utf8))
        XCTAssertTrue(wasPlain)
        XCTAssertEqual(file.save(data), .saved)
        XCTAssertTrue(AtRestCrypto.isSealed(fileAt: url))
        guard case .data(let again, let plainAgain) = file.load() else { return XCTFail("not reloaded") }
        XCTAssertEqual(again, data)
        XCTAssertFalse(plainAgain)
    }

    func testASealedFileThatCannotBeOpenedIsNeverOverwritten() throws {
        let url = directory.appendingPathComponent("h.json")
        XCTAssertEqual(SealedFile(url: url, context: "store:h", vault: vault()).save(Data("[1]".utf8)), .saved)
        let sealedBytes = try Data(contentsOf: url)

        secrets.items.removeAll()
        let lost = SealedFile(url: url, context: "store:h", vault: vault())
        if case .locked = lost.load() {} else { XCTFail("expected locked") }
        XCTAssertEqual(lost.save(Data("[2]".utf8)), .deferred(.keyLost))
        XCTAssertEqual(try Data(contentsOf: url), sealedBytes)

        lost.setAside(stamp: "1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path + ".unreadable-1"))
    }

    func testAnUnavailableKeychainDoesNotReplaceASealedFileWithPlaintext() throws {
        let url = directory.appendingPathComponent("h.json")
        XCTAssertEqual(SealedFile(url: url, context: "store:h", vault: vault()).save(Data("[1]".utf8)), .saved)
        let sealedBytes = try Data(contentsOf: url)
        secrets.unavailable = true
        XCTAssertEqual(SealedFile(url: url, context: "store:h", vault: vault()).save(Data("[2]".utf8)), .deferred(.keyUnavailable))
        XCTAssertEqual(try Data(contentsOf: url), sealedBytes)
    }

    // MARK: Fail closed

    func testNothingPlainIsWrittenWhileTheKeyIsUnavailableAndNothingIsSealedYet() throws {
        let url = directory.appendingPathComponent("h.json")
        secrets.unavailable = true
        let file = SealedFile(url: url, context: "store:h", vault: vault())
        XCTAssertEqual(file.save(Data(#"["secret-number"]"#.utf8)), .deferred(.keyUnavailable))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "plaintext reached the disk")

        // An older plain file is left as it is, not rewritten either.
        try Data("[1]".utf8).write(to: url)
        XCTAssertEqual(file.save(Data("[2]".utf8)), .deferred(.keyUnavailable))
        XCTAssertEqual(try Data(contentsOf: url), Data("[1]".utf8))

        secrets.unavailable = false
        XCTAssertEqual(file.save(Data("[2]".utf8)), .saved)
        XCTAssertTrue(AtRestCrypto.isSealed(fileAt: url))
    }

    func testASealedFileThatFailsToOpenWithTheKeyAvailableIsSetAsideNotOverwritten() throws {
        let url = directory.appendingPathComponent("h.json")
        let file = SealedFile(url: url, context: "store:h", vault: vault())
        XCTAssertEqual(file.save(Data("[1]".utf8)), .saved)
        var damaged = try Data(contentsOf: url)
        damaged[damaged.count - 3] ^= 0xFF
        try damaged.write(to: url)

        // Even a save that never loaded first must not replace it.
        XCTAssertEqual(file.save(Data("[2]".utf8)), .refused)
        XCTAssertEqual(try Data(contentsOf: url), damaged)

        guard case .missing = file.load() else { return XCTFail("a definite failure should be set aside") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let aside = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix("h.json.unreadable-") }
        XCTAssertEqual(aside.count, 1)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(aside[0])), damaged)
        XCTAssertEqual(file.save(Data("[2]".utf8)), .saved)
    }

    func testATransientReadErrorIsNeverSetAsideOrOverwritten() throws {
        let url = directory.appendingPathComponent("h.json")
        let file = SealedFile(url: url, context: "store:h", vault: vault())
        XCTAssertEqual(file.save(Data("[1]".utf8)), .saved)
        let sealedBytes = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }

        if case .locked = file.load() {} else { XCTFail("an unreadable file is locked, not missing or moved") }
        XCTAssertEqual(file.save(Data("[2]".utf8)), .refused)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), sealedBytes)
    }

    func testHistoryLoadedBeforeFirstUnlockKeepsTheSealedFileAndMergesWhenTheKeyReturns() throws {
        let url = directory.appendingPathComponent("call-history.json")
        let first = CallHistoryStore(fileURL: url, vault: vault())
        first.add(CallRecord(direction: .inbound, remoteUri: "old-1", remoteName: nil,
                             startedAt: Date(timeIntervalSince1970: 1_000), duration: 1, outcome: .answered))
        let sealedBytes = try Data(contentsOf: url)

        secrets.unavailable = true
        let store = CallHistoryStore(fileURL: url, vault: vault())
        XCTAssertTrue(store.records.isEmpty)
        store.add(CallRecord(direction: .outbound, remoteUri: "new-2", remoteName: nil,
                             startedAt: Date(timeIntervalSince1970: 2_000), duration: 1, outcome: .answered))
        XCTAssertEqual(try Data(contentsOf: url), sealedBytes, "history written over a file it could not open")
        XCTAssertEqual(store.records.map(\.remoteUri), ["new-2"], "kept in memory meanwhile")

        secrets.unavailable = false
        store.flushPending()
        XCTAssertEqual(CallHistoryStore(fileURL: url, vault: vault()).records.map(\.remoteUri), ["new-2", "old-1"])
    }

    func testHistoryThatCannotBeOpenedWithTheKeyIsSetAsideAndStartsEmpty() throws {
        let url = directory.appendingPathComponent("call-history.json")
        let v = vault()
        let first = CallHistoryStore(fileURL: url, vault: v)
        first.add(CallRecord(direction: .inbound, remoteUri: "old-1", remoteName: nil,
                             startedAt: Date(), duration: 1, outcome: .answered))
        var damaged = try Data(contentsOf: url)
        damaged[damaged.count - 3] ^= 0xFF
        try damaged.write(to: url)

        let store = CallHistoryStore(fileURL: url, vault: vault())
        XCTAssertTrue(store.records.isEmpty)
        store.add(CallRecord(direction: .outbound, remoteUri: "new-2", remoteName: nil,
                             startedAt: Date(), duration: 1, outcome: .answered))
        let aside = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix("call-history.json.unreadable-") }
        XCTAssertEqual(aside.count, 1)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(aside[0])), damaged)
        XCTAssertEqual(CallHistoryStore(fileURL: url, vault: vault()).records.map(\.remoteUri), ["new-2"])
    }

    func testTheRecordingsIndexIsNotWrittenInThePlainWhileTheKeyIsUnavailable() throws {
        let dir = directory.appendingPathComponent("recs", isDirectory: true)
        let index = dir.appendingPathComponent("index.json")
        secrets.unavailable = true
        let store = RecordingsStore(directory: dir, defaults: defaults, vault: vault())
        _ = try store.begin(callId: "c1", remoteUri: "+15557654321", remoteName: "Bob")
        XCTAssertFalse(FileManager.default.fileExists(atPath: index.path), "plaintext index")
        XCTAssertEqual(store.recordings.count, 1, "kept in memory")

        secrets.unavailable = false
        store.flushPending()
        XCTAssertTrue(AtRestCrypto.isSealed(fileAt: index))
    }

    func testARecordingsIndexThatCannotBeOpenedIsNotWrittenOver() throws {
        let dir = directory.appendingPathComponent("recs", isDirectory: true)
        let index = dir.appendingPathComponent("index.json")
        let first = RecordingsStore(directory: dir, defaults: defaults, vault: vault())
        let kept = try first.begin(callId: "c1", remoteUri: "1001", remoteName: nil)
        try Data("RIFF".utf8).write(to: kept.url)
        let sealedBytes = try Data(contentsOf: index)

        secrets.unavailable = true
        let store = RecordingsStore(directory: dir, defaults: defaults, vault: vault())
        XCTAssertTrue(store.recordings.isEmpty)
        let second = try store.begin(callId: "c2", remoteUri: "1002", remoteName: nil)
        try Data("RIFF".utf8).write(to: second.url)
        XCTAssertEqual(try Data(contentsOf: index), sealedBytes)

        secrets.unavailable = false
        store.flushPending()
        XCTAssertEqual(Set(RecordingsStore(directory: dir, defaults: defaults, vault: vault())
            .recordings.map(\.callId)), ["c1", "c2"])
    }

    func testARecordingStillOpenInTheCoreIsNotSealedHoweverOldItsFileLooks() throws {
        var clock = Date()
        let dir = directory.appendingPathComponent("recs", isDirectory: true)
        let store = RecordingsStore(directory: dir, defaults: defaults, now: { clock }, vault: vault())
        let recording = try store.begin(callId: "c1", remoteUri: "1001", remoteName: nil)
        try Data("RIFF".utf8).write(to: recording.url)
        clock = clock.addingTimeInterval(3_600)   // the file's mtime is an hour old: a quiet stretch of the call
        store.sealSettled(after: 0)
        store.waitForSealing()
        XCTAssertFalse(AtRestCrypto.isSealed(fileAt: recording.url), "sealed a file the core is still recording to")

        store.finish(callId: "c1", path: recording.url.path)
        store.sealSettled(after: 0)
        store.waitForSealing()
        XCTAssertTrue(AtRestCrypto.isSealed(fileAt: recording.url))
    }

    // MARK: The stores

    func testHistoryIsSealedOnDiskAndReloads() throws {
        let url = directory.appendingPathComponent("call-history.json")
        let v = vault()
        let store = CallHistoryStore(fileURL: url, vault: v)
        store.add(CallRecord(direction: .inbound, remoteUri: "+15551234567", remoteName: "Ann",
                             startedAt: Date(), duration: 5, outcome: .answered))
        let onDisk = try Data(contentsOf: url)
        XCTAssertTrue(AtRestCrypto.isSealed(onDisk))
        XCTAssertFalse(String(decoding: onDisk, as: UTF8.self).contains("5551234567"))
        XCTAssertEqual(CallHistoryStore(fileURL: url, vault: v).records.map(\.remoteUri), ["+15551234567"])
    }

    func testPlainHistoryFromAnEarlierBuildIsSealedAtLaunch() throws {
        let url = directory.appendingPathComponent("call-history.json")
        let legacy = CallHistoryStore(fileURL: url)
        legacy.add(CallRecord(direction: .outbound, remoteUri: "1001", remoteName: nil,
                              startedAt: Date(), duration: 1, outcome: .answered))
        XCTAssertFalse(AtRestCrypto.isSealed(fileAt: url))

        let store = CallHistoryStore(fileURL: url, vault: vault())
        XCTAssertEqual(store.records.map(\.remoteUri), ["1001"])
        XCTAssertTrue(AtRestCrypto.isSealed(fileAt: url))
    }

    func testRecordingsAreSealedAfterTheyFinishAndStillPlay() throws {
        var clock = Date()
        let dir = directory.appendingPathComponent("recs", isDirectory: true)
        let v = vault()
        let store = RecordingsStore(directory: dir, defaults: defaults, now: { clock }, vault: v)
        let recording = try store.begin(callId: "c1", remoteUri: "1001", remoteName: nil)
        let audio = Data("RIFF".utf8) + sample(5_000)
        try audio.write(to: recording.url)
        clock = clock.addingTimeInterval(60)
        store.finish(callId: "c1", path: recording.url.path)

        store.sealSettled(after: 0)
        let sealed = expectation(description: "sealed")
        DispatchQueue.global().async {
            // The seal queue is serial: a barrier behind the sweep.
            store.waitForSealing()
            sealed.fulfill()
        }
        wait(for: [sealed], timeout: 10)

        XCTAssertTrue(AtRestCrypto.isSealed(fileAt: recording.url))
        let current = try XCTUnwrap(store.recordings.first)
        XCTAssertEqual(try store.audioData(for: current), audio)
        let exported = try store.exportCopy(of: current)
        XCTAssertEqual(try Data(contentsOf: exported), audio)
        RecordingsStore.purgeExports()
        XCTAssertFalse(FileManager.default.fileExists(atPath: exported.path))
    }

    func testARecordingStillBeingWrittenIsLeftAlone() throws {
        let dir = directory.appendingPathComponent("recs", isDirectory: true)
        let store = RecordingsStore(directory: dir, defaults: defaults, vault: vault())
        let recording = try store.begin(callId: "c1", remoteUri: "1001", remoteName: nil)
        try Data("RIFF".utf8).write(to: recording.url)
        store.sealSettled(after: 0)
        store.waitForSealing()
        XCTAssertFalse(AtRestCrypto.isSealed(fileAt: recording.url), "sealed a file the core may still be writing")
    }

    func testTheRecordingsIndexIsSealed() throws {
        let dir = directory.appendingPathComponent("recs", isDirectory: true)
        let store = RecordingsStore(directory: dir, defaults: defaults, vault: vault())
        _ = try store.begin(callId: "c1", remoteUri: "+15557654321", remoteName: "Bob")
        let index = dir.appendingPathComponent("index.json")
        XCTAssertTrue(AtRestCrypto.isSealed(fileAt: index))
        XCTAssertFalse(String(decoding: try Data(contentsOf: index), as: UTF8.self).contains("5557654321"))
    }
}
