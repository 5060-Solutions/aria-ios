import XCTest
@testable import AriaKit

/// The phone's own outcome for a call laid over the PBX's record of it, so
/// the watch's Recents says what the phone's History says.
final class RecentOutcomesTests: XCTestCase {
    private func call(
        id: String, direction: String = "inbound", fromUri: String = "sip:200@pbx", toUri: String = "sip:101@pbx",
        disposition: String = "no_answer", at: TimeInterval = 0
    ) -> PbxApiClient.ServerCall {
        PbxApiClient.ServerCall(
            id: id, direction: direction, fromUri: fromUri, toUri: toUri,
            fromNumber: nil, fromName: nil, toNumber: nil, toName: nil,
            disposition: disposition, startedAt: Date(timeIntervalSince1970: at),
            answeredAt: nil, endedAt: nil, durationSecs: 0)
    }

    func testAnsweredElsewhereIsNotMissed() {
        let recents = Recents.from([call(id: "a")], ownExtension: "101", outcomes: ["a": .answeredElsewhere])
        XCTAssertEqual(recents[0].outcome, .answeredElsewhere)
        XCTAssertFalse(recents[0].missed)
    }

    func testMissedOnAnotherCallStaysMissed() {
        let recents = Recents.from([call(id: "a")], ownExtension: "101", outcomes: ["a": .missedOnAnotherCall])
        XCTAssertEqual(recents[0].outcome, .missedOnAnotherCall)
        XCTAssertTrue(recents[0].missed)
    }

    func testDeclinedIsNotMissed() {
        let recents = Recents.from([call(id: "a")], ownExtension: "101", outcomes: ["a": .declined])
        XCTAssertEqual(recents[0].outcome, .declined)
        XCTAssertFalse(recents[0].missed)
    }

    func testOnlyTheMatchingRecordIsLabeled() {
        let calls = [call(id: "a", at: 100), call(id: "b", at: 110)]
        let recents = Recents.from(calls, ownExtension: "101", outcomes: ["b": .answeredElsewhere])
        XCTAssertNil(recents[0].outcome)
        XCTAssertTrue(recents[0].missed)
        XCTAssertEqual(recents[1].outcome, .answeredElsewhere)
    }

    func testWithoutOutcomesTheRecordsOwnLabelStands() {
        let recents = Recents.from([call(id: "a")], ownExtension: "101")
        XCTAssertNil(recents[0].outcome)
        XCTAssertTrue(recents[0].missed)
    }

    /// Every outcome the phone sends is about a call that rang it: one the
    /// PBX lists as outgoing is another call, whatever the id says.
    func testAnOutgoingRecordIsNeverRelabeled() {
        let outgoing = call(id: "a", direction: "outbound", fromUri: "sip:101@pbx", toUri: "sip:200@pbx")
        let recents = Recents.from([outgoing], ownExtension: "101", outcomes: ["a": .missedOnAnotherCall])
        XCTAssertNil(recents[0].outcome)
        XCTAssertFalse(recents[0].missed)
    }

    func testMissedCountFollowsTheOutcomes() {
        let calls = [call(id: "a", at: 100), call(id: "b", at: 200), call(id: "c", at: 300)]
        let recents = Recents.from(calls, ownExtension: "101",
                                   outcomes: ["a": .answeredElsewhere, "b": .missedOnAnotherCall, "c": .declined])
        XCTAssertEqual(Recents.missed(in: recents, since: nil), 1)
    }

    // MARK: - Message

    private let sample = WatchRecentOutcomes(
        tenantDomain: "acme.example.com", extensionNumber: "101",
        outcomes: ["cdr-1": .answeredElsewhere, "cdr-2": .missedOnAnotherCall, "cdr-3": .declined])

    func testMessageRoundTrips() throws {
        let message = try sample.message()
        XCTAssertEqual(message["kind"] as? String, "recent-outcomes")
        XCTAssertEqual(WatchRecentOutcomes.from(message: message), sample)
    }

    func testAnotherKindIsNotOutcomes() throws {
        let pair = try WatchPairResult(generation: 1, deviceId: "d", error: nil).message()
        XCTAssertNil(WatchRecentOutcomes.from(message: pair))
    }

    func testStoredDataRoundTrips() {
        XCTAssertEqual(WatchRecentOutcomes.decode(sample.encoded()), sample)
        XCTAssertNil(WatchRecentOutcomes.decode(nil))
        XCTAssertNil(WatchRecentOutcomes.decode(Data("nope".utf8)))
    }

    /// A newer phone may know outcomes this watch does not: those calls keep
    /// the PBX's label, the rest still apply.
    func testUnknownOutcomesAreDropped() throws {
        let json = """
        {"tenant_domain":"acme.example.com","extension_number":"101",
         "outcomes":{"cdr-1":"answered_elsewhere","cdr-9":"something_new"}}
        """
        let message: [String: Any] = ["kind": "recent-outcomes", "body": Data(json.utf8)]
        let decoded = try XCTUnwrap(WatchRecentOutcomes.from(message: message))
        XCTAssertEqual(decoded.outcomes, ["cdr-1": .answeredElsewhere])
    }

    func testOutcomesApplyOnlyToTheSameAccount() {
        XCTAssertEqual(sample.outcomes(tenantDomain: "acme.example.com", extensionNumber: "101"), sample.outcomes)
        XCTAssertEqual(sample.outcomes(tenantDomain: "acme.example.com", extensionNumber: "102"), [:])
        XCTAssertEqual(sample.outcomes(tenantDomain: "other.example.com", extensionNumber: "101"), [:])
    }
}
