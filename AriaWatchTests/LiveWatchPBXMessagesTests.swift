@testable import AriaKit
import XCTest
@testable import AriaWatch

final class LiveWatchPBXMessagesTests: XCTestCase {
    private var pbx: LiveWatchPBX!

    override func setUp() {
        StubURLProtocol.reset()
        let (store, _) = makeTestStore()
        store.save(testPayload())
        store.jwt = "jwt-1"
        store.extensionId = "e1"
        store.tenantId = "t1"
        let session = StubURLProtocol.session()
        let make: (String) -> PbxApiClient = { PbxApiClient(baseUrl: $0, session: session, transport: StubURLProtocol.transport) }
        pbx = LiveWatchPBX(store: store, session: makeWatchSession(store: store, client: make),
                           client: { make("https://pbx.example.com") }, send: { _ in })
    }

    func testSendPostsTheBodyWithItsIdempotencyKey() async throws {
        StubURLProtocol.respond(200, """
            {"id":"m1","direction":"outbound","body":"Yes","status":"pending",
             "created_at":"2026-12-01T10:00:00Z","remote_number":"+13035550100"}
            """)
        try await pbx.send(didId: "d1", to: "+13035550100", body: "Yes", idempotencyKey: "key-1")
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.path, "/api/v1/tenants/t1/messaging/inboxes/d1/messages")
        XCTAssertEqual(request.headers["Idempotency-Key"], "key-1")
        XCTAssertEqual(request.body?["to"] as? String, "+13035550100")
        XCTAssertEqual(request.body?["body"] as? String, "Yes")
    }

    func testThreadAsksForTwentyMessages() async throws {
        StubURLProtocol.respond(200, #"{"remote_number":"+13035550100","opted_out":false,"messages":[]}"#)
        _ = try await pbx.thread(didId: "d1", number: "+13035550100")
        XCTAssertEqual(StubURLProtocol.requests.last?.url.query, "limit=20")
    }
}
