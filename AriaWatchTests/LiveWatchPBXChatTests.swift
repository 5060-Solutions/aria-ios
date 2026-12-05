@testable import AriaKit
import XCTest
@testable import AriaWatch

final class LiveWatchPBXChatTests: XCTestCase {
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

    func testConversationsAskForTheExtensionsChat() async throws {
        StubURLProtocol.respond(200, #"[{"peer_id":"p1","unread_count":1}]"#)
        let list = try await pbx.chatConversations()
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url.path, "/api/v1/extensions/e1/chat/conversations")
        XCTAssertEqual(request.url.query, "limit=50&offset=0")
        XCTAssertEqual(request.headers["Authorization"], "Bearer jwt-1")
        XCTAssertEqual(list.map(\.peerId), ["p1"])
    }

    func testMissingRouteIsUnavailable() async {
        StubURLProtocol.respond(404, "")
        do {
            _ = try await pbx.chatConversations()
            XCTFail("expected ChatUnavailable")
        } catch {
            XCTAssertTrue(error is PbxApiClient.ChatUnavailable)
        }
    }

    func testThreadAsksForThePeersMessages() async throws {
        StubURLProtocol.respond(200, "[]")
        _ = try await pbx.chatMessages(peerId: "p1", limit: 20)
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.url.path, "/api/v1/extensions/e1/messages")
        XCTAssertEqual(request.url.query, "peer_id=p1&limit=20&offset=0")
    }

    func testSendPostsTheTenantAndRecipient() async throws {
        StubURLProtocol.respond(201, """
            {"id":"m1","tenant_id":"t1","from_extension_id":"e1","to_extension_id":"p1","body":"Yes",
             "is_read":false,"created_at":"2026-12-05T10:00:00Z"}
            """)
        let sent = try await pbx.sendChat(peerId: "p1", body: "Yes")
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.path, "/api/v1/extensions/e1/messages")
        XCTAssertEqual(request.body?["tenant_id"] as? String, "t1")
        XCTAssertEqual(request.body?["to_extension_id"] as? String, "p1")
        XCTAssertEqual(request.body?["body"] as? String, "Yes")
        XCTAssertEqual(sent.id, "m1")
    }

    func testMarkReadPatchesTheMessage() async throws {
        StubURLProtocol.respond(204, "")
        try await pbx.markChatRead(id: "m1")
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.method, "PATCH")
        XCTAssertEqual(request.url.path, "/api/v1/messages/m1/read")
    }
}
