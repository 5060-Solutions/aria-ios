import XCTest
@testable import AriaKit

final class ServerCallPartyTests: XCTestCase {
    private func call(
        direction: String, fromUri: String = "sip:200@pbx", toUri: String = "sip:300@pbx",
        fromNumber: String? = nil, fromName: String? = nil,
        toNumber: String? = nil, toName: String? = nil, disposition: String = "answered"
    ) -> PbxApiClient.ServerCall {
        PbxApiClient.ServerCall(
            id: "c1", direction: direction, fromUri: fromUri, toUri: toUri,
            fromNumber: fromNumber, fromName: fromName, toNumber: toNumber, toName: toName,
            disposition: disposition, startedAt: Date(timeIntervalSince1970: 0),
            answeredAt: nil, endedAt: nil, durationSecs: 10
        )
    }

    func testInboundShowsCaller() {
        let party = ServerCallParty(
            call: call(direction: "inbound", fromNumber: "+13035550100", fromName: "Ann"), ownExtension: "101")
        XCTAssertFalse(party.outbound)
        XCTAssertEqual(party.remote, "+13035550100")
        XCTAssertEqual(party.name, "Ann")
    }

    func testOutboundShowsCallee() {
        let party = ServerCallParty(
            call: call(direction: "outbound", toNumber: "+13035550199", toName: "Bob"), ownExtension: "101")
        XCTAssertTrue(party.outbound)
        XCTAssertEqual(party.remote, "+13035550199")
        XCTAssertEqual(party.name, "Bob")
    }

    func testInternalFromSelfIsOutbound() {
        let party = ServerCallParty(
            call: call(direction: "internal", fromUri: "sip:101@pbx", toUri: "sip:102@pbx;user=phone"),
            ownExtension: "101")
        XCTAssertTrue(party.outbound)
        XCTAssertEqual(party.remote, ServerCallParty.userPart("sip:102@pbx;user=phone"))
    }

    func testMissedIsInboundUnanswered() {
        let missed = ServerCallParty(
            call: call(direction: "inbound", fromNumber: "+13035550100", disposition: "no_answer"), ownExtension: "101")
        XCTAssertTrue(missed.missed)
        let answered = ServerCallParty(
            call: call(direction: "inbound", fromNumber: "+13035550100", disposition: "answered"), ownExtension: "101")
        XCTAssertFalse(answered.missed)
    }

    func testUserPart() {
        XCTAssertEqual(ServerCallParty.userPart("sip:1001@pbx.example.com;user=phone"), "1001")
    }
}
