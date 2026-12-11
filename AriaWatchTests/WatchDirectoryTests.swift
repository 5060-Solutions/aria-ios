@testable import AriaKit
import XCTest
@testable import AriaWatch

@MainActor
final class WatchDirectoryTests: XCTestCase {
    private var folder: URL!
    private var pbx: FakeWatchPBX!

    private let ada = DirectoryEntry(extensionId: "e-1", number: "1001", displayName: "Ada Park",
                                     photo: DirectoryPhoto(url: "/api/v1/me/directory/photos/e-1", etag: "p1"),
                                     numbers: ["+13035550100"])
    private let bo = DirectoryEntry(extensionId: "e-2", number: "1002", displayName: "Bo Diaz")

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("wd-\(UUID().uuidString)")
        pbx = FakeWatchPBX()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeDirectory(scope: String? = "20|t1") -> WatchDirectory {
        WatchDirectory(pbx: pbx, scope: { scope }, persistence: FileDirectoryPersistence(folder: folder))
    }

    func testNamesRecentsAndKeypadFromTheWatchsOwnFetch() async {
        pbx.directoryResults = [.success(.updated(DirectoryListing(version: "v1", people: [ada, bo]), etag: "\"v1\""))]
        let directory = makeDirectory()
        await directory.refresh()
        XCTAssertEqual(pbx.directoryAsks, [nil])
        XCTAssertEqual(directory.name(for: "+1 303 555 0100"), "Ada Park")
        XCTAssertEqual(directory.name(for: "sip:1002@pbx"), "Bo Diaz")
        XCTAssertEqual(directory.suggestions(forDigits: "100").map(\.number), ["1001", "1002"])
        XCTAssertEqual(directory.suggestions(forDigits: "1002").map(\.displayName), ["Bo Diaz"])

        // A recent call without a name takes the directory's; one with a name keeps it.
        let unnamed = RecentCall(id: "c1", name: nil, number: "3035550100", dialable: "3035550100",
                                 outbound: false, missed: true, startedAt: Date())
        XCTAssertEqual(unnamed.named(by: directory).name, "Ada Park")
        let named = RecentCall(id: "c2", name: "Carrier", number: "1002", dialable: "1002",
                               outbound: true, missed: false, startedAt: Date())
        XCTAssertEqual(named.named(by: directory).name, "Carrier")
        XCTAssertNil(unnamed.named(by: nil).name)

        // The next launch starts from disk and asks conditionally.
        let relaunched = makeDirectory()
        XCTAssertEqual(relaunched.name(for: "1001"), "Ada Park")
        await relaunched.refresh()
        XCTAssertEqual(pbx.directoryAsks, [nil, "\"v1\""])
    }

    func testPhotosAreTheSmallSize() async {
        pbx.directoryResults = [.success(.updated(DirectoryListing(version: "v1", people: [ada]), etag: nil))]
        pbx.photoResult = .success(.image(Data([7]), etag: "\"e\""))
        let directory = makeDirectory()
        await directory.refresh()
        let photo = await directory.photo(for: ada)
        XCTAssertEqual(photo, Data([7]))
        XCTAssertEqual(pbx.photoAsks.map(\.size), [.small])
        XCTAssertEqual(directory.cachedPhoto(for: ada), Data([7]))
    }

    func testMissingRouteLeavesNoNames() async {
        pbx.directoryResults = [.success(.unavailable)]
        let directory = makeDirectory()
        await directory.refresh()
        XCTAssertEqual(directory.entries, [])
        XCTAssertNil(directory.name(for: "1001"))
        XCTAssertEqual(directory.suggestions(forDigits: "1"), [])
    }

    func testAnotherAccountNeverSeesTheCopy() async {
        pbx.directoryResults = [.success(.updated(DirectoryListing(version: "v1", people: [ada]), etag: nil))]
        await makeDirectory().refresh()
        XCTAssertNil(makeDirectory(scope: "21|t2").name(for: "1001"))
        XCTAssertNil(makeDirectory(scope: nil).name(for: "1001"))
    }
}

final class LiveWatchPBXDirectoryTests: XCTestCase {
    private var pbx: LiveWatchPBX!

    override func setUp() {
        StubURLProtocol.reset()
        let store = makeTestStore().0
        store.save(testPayload())
        store.jwt = "jwt-1"
        store.extensionId = "e1"
        store.tenantId = "t1"
        store.heldGeneration = 20
        let session = StubURLProtocol.session()
        let make: (String) -> PbxApiClient = { PbxApiClient(baseUrl: $0, session: session, transport: StubURLProtocol.transport) }
        pbx = LiveWatchPBX(store: store, session: makeWatchSession(store: store, client: make),
                           client: { make("https://pbx.example.com") }, send: { _ in })
    }

    func testDirectoryUsesTheWatchsOwnToken() async throws {
        StubURLProtocol.respond(200, #"{"version":"v1","people":[{"extension_id":"e-1","number":"1001","display_name":"Ada"}]}"#)
        let result = try await pbx.directory(ifNoneMatch: "\"v0\"")
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.url.path, "/api/v1/me/directory")
        XCTAssertEqual(request.headers["Authorization"], "Bearer jwt-1")
        XCTAssertEqual(request.headers["If-None-Match"], "\"v0\"")
        guard case .updated(let listing, _) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(listing.people.map(\.displayName), ["Ada"])
    }

    func testPhotoAsksFor96Pixels() async throws {
        StubURLProtocol.respond(404, "")
        let result = try await pbx.directoryPhoto(path: "/api/v1/me/directory/photos/e-1", size: .small,
                                                  ifNoneMatch: nil)
        XCTAssertEqual(result, .missing)
        XCTAssertEqual(StubURLProtocol.requests.last?.url.query, "size=96")
    }

    func testMissingRouteIsUnavailable() async throws {
        StubURLProtocol.respond(405, "")
        let result = try await pbx.directory(ifNoneMatch: nil)
        XCTAssertEqual(result, .unavailable)
    }
}
