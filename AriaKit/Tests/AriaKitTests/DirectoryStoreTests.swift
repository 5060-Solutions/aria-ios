import Foundation
import XCTest
@testable import AriaKit

final class DirectoryMatchingTests: XCTestCase {
    private let ada = DirectoryEntry(extensionId: "e-1", number: "1001", displayName: "Ada Park",
                                     title: "Engineer", department: "Research", numbers: ["+13035550100"])
    private let bo = DirectoryEntry(extensionId: "e-2", number: "1002", displayName: "Bo Núñez",
                                    department: "Sales")
    private let sales = DirectoryEntry(extensionId: "e-9", number: "2000", displayName: "Sales Team",
                                       numbers: ["+13035550199"], kind: .ringGroup)

    func testMatchesByExtensionAndCompanyNumberInAnyFormat() {
        let index = DirectoryIndex([ada, bo, sales])
        XCTAssertEqual(index.entry(for: "1001")?.displayName, "Ada Park")
        XCTAssertEqual(index.entry(for: "sip:1002@acme.example.com;user=phone")?.displayName, "Bo Núñez")
        XCTAssertEqual(index.entry(for: "+1 (303) 555-0100")?.displayName, "Ada Park")
        XCTAssertEqual(index.entry(for: "3035550100")?.displayName, "Ada Park")
        XCTAssertEqual(index.entry(for: "13035550199")?.displayName, "Sales Team")
        XCTAssertEqual(index.entry(for: "tel:+13035550199")?.displayName, "Sales Team")
        XCTAssertNil(index.entry(for: "1003"))
        XCTAssertNil(index.entry(for: "+13035550101"))
        XCTAssertNil(index.entry(for: "anonymous"))
        XCTAssertNil(index.entry(for: ""))
    }

    func testTheFirstEntryWinsASharedNumber() {
        let other = DirectoryEntry(extensionId: "e-5", number: "1005", displayName: "Second",
                                   numbers: ["+13035550100"])
        XCTAssertEqual(DirectoryIndex([ada, other]).entry(for: "+13035550100")?.extensionId, "e-1")
    }

    func testKeypadSuggestions() {
        let index = DirectoryIndex([ada, bo, sales])
        XCTAssertEqual(index.suggestions(forDigits: "100").map(\.extensionId), ["e-1", "e-2"])
        XCTAssertEqual(index.suggestions(forDigits: "1002").map(\.extensionId), ["e-2"])
        XCTAssertEqual(index.suggestions(forDigits: "303555").map(\.extensionId), ["e-1", "e-9"])
        XCTAssertEqual(index.suggestions(forDigits: "1303555019").map(\.extensionId), ["e-9"])
        XCTAssertEqual(index.suggestions(forDigits: "100", limit: 1).count, 1)
        XCTAssertEqual(index.suggestions(forDigits: ""), [])
        XCTAssertEqual(index.suggestions(forDigits: "*72"), [])
    }

    func testSearchFoldsCaseAndAccentsAndMatchesDigits() {
        let all = [ada, bo, sales]
        XCTAssertEqual(DirectorySearch.filter(all, query: "nunez").map(\.extensionId), ["e-2"])
        XCTAssertEqual(DirectorySearch.filter(all, query: "ENGINEER").map(\.extensionId), ["e-1"])
        XCTAssertEqual(DirectorySearch.filter(all, query: "sales").map(\.extensionId), ["e-2", "e-9"])
        XCTAssertEqual(DirectorySearch.filter(all, query: "(303) 555-0199").map(\.extensionId), ["e-9"])
        XCTAssertEqual(DirectorySearch.filter(all, query: "100").map(\.extensionId), ["e-1", "e-2"])
        XCTAssertEqual(DirectorySearch.filter(all, query: "  ").count, 3)
        XCTAssertEqual(DirectorySearch.filter(all, query: "zzz"), [])
    }

    func testChangedEventParses() {
        XCTAssertEqual(DirectoryChangedEvent.parse(#"{"type":"directory_changed","tenant_id":"t","version":"v8"}"#),
                       DirectoryChangedEvent(version: "v8"))
        XCTAssertEqual(DirectoryChangedEvent.parse(#"{"type":"directory.changed"}"#),
                       DirectoryChangedEvent(version: nil))
        XCTAssertNil(DirectoryChangedEvent.parse(#"{"type":"sms_received"}"#))
        XCTAssertNil(DirectoryChangedEvent.parse("not json"))
    }
}

/// A backend answering from queues, recording what it was asked.
final class FakeDirectoryBackend: DirectoryBackend, @unchecked Sendable {
    var listings: [Result<DirectoryFetch, Error>] = []
    var photoResults: [Result<DirectoryPhotoFetch, Error>] = []
    private(set) var directoryAsks: [String?] = []
    private(set) var photoAsks: [(path: String, size: DirectoryPhotoSize, ifNoneMatch: String?)] = []
    /// Held until released, to test joining.
    var gate: (() async -> Void)?

    func fetchDirectory(ifNoneMatch: String?) async throws -> DirectoryFetch {
        directoryAsks.append(ifNoneMatch)
        if let gate { await gate() }
        guard !listings.isEmpty else { return .notModified }
        return try listings.removeFirst().get()
    }

    func fetchPhoto(path: String, size: DirectoryPhotoSize, ifNoneMatch: String?) async throws -> DirectoryPhotoFetch {
        photoAsks.append((path, size, ifNoneMatch))
        guard !photoResults.isEmpty else { return .missing }
        return try photoResults.removeFirst().get()
    }
}

final class DirectoryStoreTests: XCTestCase {
    private var folder: URL!
    private var backend: FakeDirectoryBackend!
    private var scope: String? = "https://pbx|t1"

    private let ada = DirectoryEntry(extensionId: "e-1", number: "1001", displayName: "Ada Park",
                                     photo: DirectoryPhoto(url: "/api/v1/me/directory/photos/e-1", etag: "p1"),
                                     numbers: ["+13035550100"])
    private let bo = DirectoryEntry(extensionId: "e-2", number: "1002", displayName: "Bo Diaz")

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("dir-\(UUID().uuidString)")
        backend = FakeDirectoryBackend()
        scope = "https://pbx|t1"
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func makeStore() -> DirectoryStore {
        DirectoryStore(scope: { [unowned self] in scope }, backend: backend,
                       persistence: FileDirectoryPersistence(folder: folder))
    }

    func testRefreshLoadsPersistsAndSendsTheETagNextTime() async {
        backend.listings = [.success(.updated(DirectoryListing(version: "v1", people: [ada, bo]), etag: "\"v1\""))]
        let store = makeStore()
        var changes = 0
        store.onChange = { changes += 1 }
        await store.refresh()
        XCTAssertEqual(store.entries.map(\.extensionId), ["e-1", "e-2"])
        XCTAssertEqual(store.entry(for: "+1 303 555 0100")?.displayName, "Ada Park")
        XCTAssertEqual(store.version, "v1")
        XCTAssertGreaterThanOrEqual(changes, 1)

        // A new launch reads the disk copy before asking, then asks
        // conditionally and keeps it on a 304.
        let relaunched = makeStore()
        XCTAssertEqual(relaunched.entry(for: "1002")?.displayName, "Bo Diaz")
        await relaunched.refresh()
        XCTAssertEqual(backend.directoryAsks, [nil, "\"v1\""])
        XCTAssertEqual(relaunched.entries.count, 2)
    }

    func testAMissingETagHeaderFallsBackToTheQuotedVersion() async {
        backend.listings = [.success(.updated(DirectoryListing(version: "v3", people: [bo]), etag: nil))]
        let store = makeStore()
        await store.refresh()
        await store.refresh()
        XCTAssertEqual(backend.directoryAsks, [nil, "\"v3\""])
    }

    func testFailuresKeepTheCopyHeld() async {
        backend.listings = [
            .success(.updated(DirectoryListing(version: "v1", people: [ada]), etag: "\"v1\"")),
            .failure(PbxApiClient.ApiError.httpError(statusCode: 401, message: "")),
            .failure(URLError(.notConnectedToInternet)),
        ]
        let store = makeStore()
        await store.refresh()
        await store.refresh()
        await store.refresh()
        XCTAssertEqual(store.entries.map(\.extensionId), ["e-1"])
        XCTAssertTrue(store.isAvailable)
    }

    func testRouteMissingHidesTheDirectoryAndClearsTheDisk() async {
        backend.listings = [
            .success(.updated(DirectoryListing(version: "v1", people: [ada]), etag: "\"v1\"")),
            .success(.unavailable),
        ]
        let store = makeStore()
        await store.refresh()
        await store.refresh()
        XCTAssertFalse(store.isAvailable)
        XCTAssertEqual(store.entries, [])
        XCTAssertNil(store.entry(for: "1001"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testAnotherAccountsCopyIsNeverShown() async {
        backend.listings = [.success(.updated(DirectoryListing(version: "v1", people: [ada]), etag: nil))]
        let store = makeStore()
        await store.refresh()
        XCTAssertNotNil(store.entry(for: "1001"))
        scope = "https://pbx|t2"
        XCTAssertNil(store.entry(for: "1001"))
        XCTAssertNil(makeStore().entry(for: "1001"))
        scope = nil
        XCTAssertEqual(store.entries, [])
    }

    func testAnAnswerForAnAccountSignedOutMeanwhileIsDropped() async {
        backend.listings = [.success(.updated(DirectoryListing(version: "v1", people: [ada]), etag: nil))]
        backend.gate = { [unowned self] in scope = "https://pbx|t2" }
        let store = makeStore()
        await store.refresh()
        XCTAssertEqual(store.entries, [])
    }

    func testChangedEventSkipsTheVersionHeldAndRefetchesOthers() async {
        backend.listings = [
            .success(.updated(DirectoryListing(version: "v1", people: [ada]), etag: "\"v1\"")),
            .success(.updated(DirectoryListing(version: "v2", people: [ada, bo]), etag: "\"v2\"")),
        ]
        let store = makeStore()
        await store.refresh()
        await store.directoryChanged(version: "v1")
        XCTAssertEqual(backend.directoryAsks.count, 1)
        await store.directoryChanged(version: "v2")
        XCTAssertEqual(backend.directoryAsks.count, 2)
        XCTAssertEqual(store.entries.count, 2)
    }

    func testConcurrentRefreshesJoin() async {
        backend.listings = [.success(.updated(DirectoryListing(version: "v1", people: [ada]), etag: nil))]
        backend.gate = { try? await Task.sleep(nanoseconds: 50_000_000) }
        let store = makeStore()
        async let first: Void = store.refresh()
        async let second: Void = store.refresh()
        _ = await (first, second)
        XCTAssertEqual(backend.directoryAsks.count, 1)
    }

    func testPhotoIsFetchedOnceThenServedFromCacheAndDisk() async {
        backend.listings = [.success(.updated(DirectoryListing(version: "v1", people: [ada, bo]), etag: nil))]
        backend.photoResults = [.success(.image(Data([1, 2]), etag: "\"p1-96\""))]
        let store = makeStore()
        await store.refresh()
        let first = await store.photo(for: ada, size: .small)
        XCTAssertEqual(first, Data([1, 2]))
        let again = await store.photo(for: ada, size: .small)
        XCTAssertEqual(again, Data([1, 2]))
        XCTAssertEqual(backend.photoAsks.count, 1)
        XCTAssertEqual(backend.photoAsks.first?.path, "/api/v1/me/directory/photos/e-1")
        XCTAssertEqual(backend.photoAsks.first?.size, .small)
        // A group or a person without a photo asks nothing.
        let none = await store.photo(for: bo, size: .small)
        XCTAssertNil(none)
        XCTAssertEqual(backend.photoAsks.count, 1)
        // Another launch has it on disk.
        XCTAssertEqual(makeStore().cachedPhoto(for: ada, size: .small), Data([1, 2]))
    }

    func testAChangedPhotoETagRefetchesConditionally() async {
        backend.listings = [.success(.updated(DirectoryListing(version: "v1", people: [ada]), etag: nil))]
        backend.photoResults = [
            .success(.image(Data([1]), etag: "\"p1-192\"")),
            .success(.notModified),
        ]
        let store = makeStore()
        await store.refresh()
        _ = await store.photo(for: ada, size: .medium)
        let changed = DirectoryEntry(extensionId: "e-1", number: "1001", displayName: "Ada Park",
                                     photo: DirectoryPhoto(url: ada.photo!.url, etag: "p2"))
        XCTAssertNil(store.cachedPhoto(for: changed, size: .medium))
        let data = await store.photo(for: changed, size: .medium)
        XCTAssertEqual(data, Data([1]))
        XCTAssertEqual(backend.photoAsks.map(\.ifNoneMatch), [nil, "\"p1-192\""])
        XCTAssertEqual(store.cachedPhoto(for: changed, size: .medium), Data([1]))
    }

    func testAPhotoGoneIsForgotten() async {
        backend.listings = [.success(.updated(DirectoryListing(version: "v1", people: [ada]), etag: nil))]
        backend.photoResults = [.success(.missing)]
        let store = makeStore()
        await store.refresh()
        let data = await store.photo(for: ada, size: .large)
        XCTAssertNil(data)
        XCTAssertNil(store.cachedPhoto(for: ada, size: .large))
    }

    func testResetForgetsEverything() async {
        backend.listings = [.success(.updated(DirectoryListing(version: "v1", people: [ada]), etag: nil))]
        backend.photoResults = [.success(.image(Data([1]), etag: nil))]
        let store = makeStore()
        await store.refresh()
        _ = await store.photo(for: ada, size: .small)
        store.reset()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertNil(store.cachedPhoto(for: ada, size: .small))
        XCTAssertEqual(store.entries, [])
    }

    func testALockedDiskCopyIsReadOnceItUnlocks() async {
        backend.listings = [.success(.updated(DirectoryListing(version: "v1", people: [ada]), etag: nil))]
        await makeStore().refresh()
        let locked = LockablePersistence(FileDirectoryPersistence(folder: folder))
        locked.locked = true
        let store = DirectoryStore(scope: { "https://pbx|t1" }, backend: nil, persistence: locked)
        XCTAssertNil(store.entry(for: "1001"))
        locked.locked = false
        XCTAssertEqual(store.entry(for: "1001")?.displayName, "Ada Park")
    }

    func testFileNamesAreNeverPaths() {
        XCTAssertTrue(DirectoryStore.isSafeName("photo-6f1c-96"))
        XCTAssertFalse(DirectoryStore.isSafeName("../x"))
        XCTAssertFalse(DirectoryStore.isSafeName("a/b"))
        XCTAssertFalse(DirectoryStore.isSafeName(".hidden"))
        XCTAssertFalse(DirectoryStore.isSafeName(""))
    }
}

/// Persistence that can pretend to be before first unlock.
final class LockablePersistence: DirectoryPersistence, @unchecked Sendable {
    let inner: DirectoryPersistence
    var locked = false
    init(_ inner: DirectoryPersistence) { self.inner = inner }
    var isLocked: Bool { locked }
    func load(_ name: String) -> Data? { locked ? nil : inner.load(name) }
    func save(_ data: Data, as name: String) { inner.save(data, as: name) }
    func remove(_ name: String) { inner.remove(name) }
    func removeAll() { inner.removeAll() }
}
