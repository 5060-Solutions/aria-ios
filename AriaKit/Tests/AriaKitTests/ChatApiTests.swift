import Foundation
import XCTest
@testable import AriaKit

final class ChatApiTests: XCTestCase {
    private var requests: [URLRequest] = []
    private var bodies: [[String: Any]?] = []
    private var status = 200
    private var payload = "[]"
    private var client: PbxApiClient!

    override func setUp() {
        super.setUp()
        requests = []
        bodies = []
        status = 200
        payload = "[]"
        client = PbxApiClient(baseUrl: "https://pbx.example.com", transport: { [unowned self] request, _ in
            requests.append(request)
            bodies.append(request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: nil)!
            return (Data(payload.utf8), response)
        })
    }

    func testConversationsUrlCarriesLimitAndOffset() async throws {
        _ = try await client.chatConversations(jwt: "j", extensionId: "e1", limit: 30, offset: 60)
        let url = try XCTUnwrap(requests.last?.url)
        XCTAssertEqual(url.path, "/api/v1/extensions/e1/chat/conversations")
        XCTAssertEqual(url.query, "limit=30&offset=60")
        XCTAssertEqual(requests.last?.httpMethod, "GET")
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer j")
    }

    func testConversationsLimitIsClampedToTheServersRange() async throws {
        _ = try await client.chatConversations(jwt: "j", extensionId: "e1", limit: 500)
        XCTAssertEqual(requests.last?.url?.query, "limit=100&offset=0")
        _ = try await client.chatConversations(jwt: "j", extensionId: "e1", limit: 0)
        XCTAssertEqual(requests.last?.url?.query, "limit=1&offset=0")
    }

    func testConversationsDecodeLeniently() async throws {
        payload = """
        [{"peer_id":"p1","extension_number":"102","display_name":"Sam Ortiz",
          "last_message_preview":"See you at 3","last_message_at":"2026-12-05T10:00:00Z",
          "last_message_from_me":true,"unread_count":2,"something_new":{"a":1}},
         {"peer_id":"p2"}]
        """
        let list = try await client.chatConversations(jwt: "j", extensionId: "e1")
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(list[0].peerId, "p1")
        XCTAssertEqual(list[0].id, "p1")
        XCTAssertEqual(list[0].extensionNumber, "102")
        XCTAssertEqual(list[0].displayName, "Sam Ortiz")
        XCTAssertEqual(list[0].lastMessagePreview, "See you at 3")
        XCTAssertTrue(list[0].lastMessageFromMe)
        XCTAssertEqual(list[0].unreadCount, 2)
        XCTAssertEqual(list[1].extensionNumber, "")
        XCTAssertNil(list[1].displayName)
        XCTAssertEqual(list[1].lastMessagePreview, "")
        XCTAssertEqual(list[1].lastMessageAt, .distantPast)
        XCTAssertFalse(list[1].lastMessageFromMe)
        XCTAssertEqual(list[1].unreadCount, 0)
    }

    func testMissingRouteMeansChatIsUnavailable() async {
        status = 404
        payload = ""
        do {
            _ = try await client.chatConversations(jwt: "j", extensionId: "e1")
            XCTFail("expected ChatUnavailable")
        } catch {
            XCTAssertTrue(error is PbxApiClient.ChatUnavailable)
        }
    }

    func testForbiddenMeansChatIsUnavailable() async {
        status = 403
        do {
            _ = try await client.chatConversations(jwt: "j", extensionId: "e1")
            XCTFail("expected ChatUnavailable")
        } catch {
            XCTAssertTrue(error is PbxApiClient.ChatUnavailable)
        }
    }

    func testOtherFailuresStayHttpErrors() async {
        status = 500
        do {
            _ = try await client.chatConversations(jwt: "j", extensionId: "e1")
            XCTFail("expected an error")
        } catch PbxApiClient.ApiError.httpError(let code, _) {
            XCTAssertEqual(code, 500)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testMessagesUrlNamesThePeer() async throws {
        payload = """
        [{"id":"m1","tenant_id":"t1","from_extension_id":"p1","to_extension_id":"e1","body":"Hi",
          "is_read":false,"created_at":"2026-12-05T10:00:00.250Z","extra":1}]
        """
        let list = try await client.chatMessages(jwt: "j", extensionId: "e1", peerId: "p1", limit: 20)
        let url = try XCTUnwrap(requests.last?.url)
        XCTAssertEqual(url.path, "/api/v1/extensions/e1/messages")
        XCTAssertEqual(url.query, "peer_id=p1&limit=20&offset=0")
        XCTAssertEqual(list.first?.id, "m1")
        XCTAssertEqual(list.first?.fromExtensionId, "p1")
        XCTAssertEqual(list.first?.toExtensionId, "e1")
        XCTAssertEqual(list.first?.body, "Hi")
        XCTAssertEqual(list.first?.isRead, false)
    }

    func testSendPostsTheDocumentedBody() async throws {
        status = 201
        payload = """
        {"id":"m9","tenant_id":"t1","from_extension_id":"e1","to_extension_id":"p1","body":"On my way",
         "is_read":false,"created_at":"2026-12-05T10:00:00Z"}
        """
        let sent = try await client.sendChatMessage(jwt: "j", extensionId: "e1", tenantId: "t1",
                                                    toExtensionId: "p1", body: "On my way",
                                                    clientMessageId: "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(requests.last?.httpMethod, "POST")
        XCTAssertEqual(requests.last?.url?.path, "/api/v1/extensions/e1/messages")
        let body = try XCTUnwrap(bodies.last ?? nil)
        XCTAssertEqual(body["tenant_id"] as? String, "t1")
        XCTAssertEqual(body["to_extension_id"] as? String, "p1")
        XCTAssertEqual(body["body"] as? String, "On my way")
        XCTAssertEqual(body["client_message_id"] as? String, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(sent.id, "m9")
    }

    /// A repeat of a send answers 200 with the original message.
    func testSendDecodesBothCreatedAndRepeat() async throws {
        payload = """
        {"id":"m9","tenant_id":"t1","from_extension_id":"e1","to_extension_id":"p1","body":"On my way",
         "is_read":false,"created_at":"2026-12-05T10:00:00Z"}
        """
        for code in [201, 200] {
            status = code
            let sent = try await client.sendChatMessage(jwt: "j", extensionId: "e1", tenantId: "t1",
                                                        toExtensionId: "p1", body: "On my way",
                                                        clientMessageId: "id-1")
            XCTAssertEqual(sent.id, "m9")
        }
    }

    func testMarkReadPatchesTheMessage() async throws {
        status = 204
        payload = ""
        try await client.markChatMessageRead(jwt: "j", id: "m1")
        XCTAssertEqual(requests.last?.httpMethod, "PATCH")
        XCTAssertEqual(requests.last?.url?.path, "/api/v1/messages/m1/read")
    }

    func testIdsCannotChangeTheRoute() async {
        do {
            _ = try await client.chatMessages(jwt: "j", extensionId: "e1", peerId: "../x")
            XCTFail("expected invalidURL")
        } catch {
            XCTAssertTrue(requests.isEmpty)
        }
    }
}
