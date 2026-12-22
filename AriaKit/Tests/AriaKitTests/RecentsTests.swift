import XCTest
@testable import AriaKit

final class RecentsTests: XCTestCase {
    private func call(
        id: String = "c1", direction: String, fromUri: String = "sip:200@pbx", toUri: String = "sip:300@pbx",
        fromNumber: String? = nil, fromName: String? = nil,
        toNumber: String? = nil, toName: String? = nil,
        disposition: String = "answered", at: TimeInterval = 0
    ) -> PbxApiClient.ServerCall {
        PbxApiClient.ServerCall(
            id: id, direction: direction, fromUri: fromUri, toUri: toUri,
            fromNumber: fromNumber, fromName: fromName, toNumber: toNumber, toName: toName,
            disposition: disposition, startedAt: Date(timeIntervalSince1970: at),
            answeredAt: nil, endedAt: nil, durationSecs: 10
        )
    }

    func testInboundShowsCaller() {
        let recents = Recents.from(
            [call(direction: "inbound", fromNumber: "+13035550100", fromName: "Ann")], ownExtension: "101")
        XCTAssertEqual(recents.count, 1)
        XCTAssertEqual(recents[0].name, "Ann")
        XCTAssertEqual(recents[0].number, "+13035550100")
        XCTAssertEqual(recents[0].dialable, "+13035550100")
        XCTAssertFalse(recents[0].outbound)
        XCTAssertFalse(recents[0].missed)
    }

    func testDialableFromSipUri() {
        let internalCall = call(direction: "inbound", fromUri: "sip:101@pbx.example")
        let named = call(direction: "inbound", fromUri: "sip:alice@pbx")
        let recents = Recents.from([internalCall, named], ownExtension: "300")
        XCTAssertEqual(recents[0].dialable, "101")
        XCTAssertEqual(recents[1].dialable, "alice")
    }

    func testAnonymousAddressAndPrivateNamesOverrideOtherFields() {
        let calls = [
            call(direction: "inbound", fromUri: "sip:anonymous@office", fromNumber: "204", fromName: "Dana"),
            call(direction: "inbound", fromUri: "sip:204@anonymous.invalid", fromNumber: "204", fromName: "Dana"),
            call(direction: "inbound", fromUri: "Restricted <sip:204@office>", fromNumber: "204", fromName: "Dana"),
            call(direction: "inbound", fromUri: "sip:204@office", fromNumber: "204", fromName: "Withheld"),
            call(direction: "inbound", fromUri: "sip:204@office", fromNumber: "private", fromName: "Dana"),
        ]
        for recent in Recents.from(calls, ownExtension: "101") {
            XCTAssertNil(recent.name)
            XCTAssertEqual(recent.number, "")
            XCTAssertNil(recent.dialable)
        }
    }

    func testForwardedRecordKeepsExtensionButDropsTheProviderLabel() {
        let record = call(direction: "inbound", fromUri: "Desk <SIPS:204@192.0.2.10:5061>", fromName: "office.example")
        let recent = Recents.from([record], ownExtension: "101")[0]
        XCTAssertNil(recent.name)
        XCTAssertEqual(recent.number, "204")
        XCTAssertEqual(recent.dialable, "204")
    }

    func testAnonymousIsNotDialable() {
        let calls = [
            call(direction: "inbound", fromUri: "sip:anonymous@anonymous.invalid"),
            call(direction: "inbound", fromUri: "sip:Anonymous@pbx"),
            call(direction: "inbound", fromUri: "sip:@pbx"),
        ]
        for recent in Recents.from(calls, ownExtension: "300") {
            XCTAssertNil(recent.dialable)
        }
    }

    func testMissedSinceCountsOnlyNewer() {
        let calls = [
            call(id: "a", direction: "inbound", disposition: "no_answer", at: 100),
            call(id: "b", direction: "inbound", disposition: "answered", at: 200),
            call(id: "c", direction: "inbound", disposition: "no_answer", at: 300),
            call(id: "d", direction: "outbound", disposition: "no_answer", at: 400),
        ]
        let recents = Recents.from(calls, ownExtension: "101")
        XCTAssertEqual(Recents.missed(in: recents, since: Date(timeIntervalSince1970: 200)), 1)
        XCTAssertEqual(Recents.missed(in: recents, since: nil), 2)
    }
}
