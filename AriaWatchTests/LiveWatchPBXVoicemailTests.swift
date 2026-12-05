@testable import AriaKit
import XCTest
@testable import AriaWatch

final class LiveWatchPBXVoicemailTests: XCTestCase {
    private var store: WatchAccountStore!
    private var pbx: LiveWatchPBX!

    override func setUp() {
        StubURLProtocol.reset()
        (store, _) = makeTestStore()
        store.save(testPayload())
        store.jwt = "jwt-1"
        store.extensionId = "e1"
        store.tenantId = "t1"
        let session = StubURLProtocol.session()
        let make: (String) -> PbxApiClient = { PbxApiClient(baseUrl: $0, session: session, transport: StubURLProtocol.transport) }
        pbx = LiveWatchPBX(store: store, session: makeWatchSession(store: store, client: make),
                           client: { make("https://pbx.example.com") }, send: { _ in })
    }

    private let messagesJSON = """
        [{"id":"m1","box_id":"b1","caller_id":"200","duration_secs":5,"read":false,
          "created_at":"2026-12-01T10:00:00Z","transcription":"hello"}]
        """

    private func answerBoxAndMessages() {
        StubURLProtocol.handler = { [messagesJSON] request in
            if request.url!.path.hasSuffix("/voicemail") { return (200, Data(#"{"id":"b1"}"#.utf8)) }
            return (200, Data(messagesJSON.utf8))
        }
    }

    func testFindsBoxThenLists() async throws {
        answerBoxAndMessages()
        let messages = try await pbx.voicemailMessages()
        XCTAssertEqual(messages?.map(\.id), ["m1"])
        XCTAssertEqual(StubURLProtocol.requests.map(\.path),
                       ["/api/v1/extensions/e1/voicemail", "/api/v1/voicemail/boxes/b1/messages"])
        XCTAssertEqual(StubURLProtocol.requests.first?.method, "GET")
    }

    func testBoxIsCached() async throws {
        answerBoxAndMessages()
        _ = try await pbx.voicemailMessages()
        StubURLProtocol.requests = []
        _ = try await pbx.voicemailMessages()
        XCTAssertEqual(StubURLProtocol.requests.map(\.path), ["/api/v1/voicemail/boxes/b1/messages"])
    }

    func testBoxCacheFollowsTheAccount() async throws {
        answerBoxAndMessages()
        _ = try await pbx.voicemailMessages()
        store.extensionId = "e2"
        StubURLProtocol.requests = []
        _ = try await pbx.voicemailMessages()
        XCTAssertEqual(StubURLProtocol.requests.first?.path, "/api/v1/extensions/e2/voicemail")
    }

    func testNoBoxIsNil() async throws {
        StubURLProtocol.respond(404, #"{"error":"none"}"#)
        let messages = try await pbx.voicemailMessages()
        XCTAssertNil(messages)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testAudioUsesTheGrantNotTheJWT() async throws {
        StubURLProtocol.handler = { request in
            if request.url!.path.hasSuffix("/audio-grant") { return (200, Data(#"{"token":"t","expires_in":60}"#.utf8)) }
            return (200, Data("audio".utf8))
        }
        let url = try await pbx.downloadVoicemailAudio(id: "m1")
        defer { try? FileManager.default.removeItem(at: url) }
        let requests = StubURLProtocol.requests
        XCTAssertEqual(requests.map(\.method), ["POST", "GET"])
        XCTAssertEqual(requests[0].path, "/api/v1/voicemail/messages/m1/audio-grant")
        XCTAssertEqual(requests[0].headers["Authorization"], "Bearer jwt-1")
        XCTAssertEqual(requests[1].path, "/api/v1/voicemail/messages/m1/audio")
        XCTAssertEqual(requests[1].url.query, "token=t")
        XCTAssertNil(requests[1].headers["Authorization"])
        XCTAssertEqual(try Data(contentsOf: url), Data("audio".utf8))
    }
}
