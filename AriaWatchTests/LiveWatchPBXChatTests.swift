@testable import AriaKit
import XCTest
@testable import AriaWatch

final class LiveWatchPBXChatTests: XCTestCase {
    private var pbx: LiveWatchPBX!
    private var store: WatchAccountStore!

    override func setUp() {
        StubURLProtocol.reset()
        store = makeTestStore().0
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
        let sent = try await pbx.sendChat(peerId: "p1", body: "Yes", clientMessageId: "id-1")
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.path, "/api/v1/extensions/e1/messages")
        XCTAssertEqual(request.body?["tenant_id"] as? String, "t1")
        XCTAssertEqual(request.body?["to_extension_id"] as? String, "p1")
        XCTAssertEqual(request.body?["body"] as? String, "Yes")
        XCTAssertEqual(request.body?["client_message_id"] as? String, "id-1")
        XCTAssertEqual(sent.id, "m1")
    }

    func testMarkReadPatchesTheMessage() async throws {
        StubURLProtocol.respond(204, "")
        try await pbx.markChatRead(id: "m1")
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.method, "PATCH")
        XCTAssertEqual(request.url.path, "/api/v1/messages/m1/read")
    }

    /// An account switch while a request is out: the 401 retry would log in
    /// with the new account and send its JWT to the old account's server.
    func testA401RetryAfterAnAccountSwitchNeverReachesTheOldServer() async throws {
        let store = try XCTUnwrap(store)
        var chatRequests = 0
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/extension-login") { return (200, Data(loginJSON.utf8)) }
            chatRequests += 1
            store.wipe()
            store.save(testPayload(generation: 30, extensionNumber: "102"))
            store.heldGeneration = 30
            return (401, Data())
        }
        do {
            _ = try await pbx.chatConversations()
            XCTFail("expected notSignedIn")
        } catch {
            XCTAssertEqual(error as? PbxSessionError, .notSignedIn)
        }
        XCTAssertEqual(chatRequests, 1, "the old server saw the first request only")
    }
}
