import XCTest
@testable import AriaSoftphone

final class DialerTests: XCTestCase {
    // MARK: Formatting

    // MARK: Matching

    func testMatchesAcrossFormats() {
        let matcher = ContactMatcher(entries: [.init(name: "Priya Raman", number: "+1 (415) 555-0142")])
        XCTAssertEqual(matcher.name(for: "4155550142"), "Priya Raman")
        XCTAssertEqual(matcher.name(for: "+14155550142"), "Priya Raman")
        XCTAssertEqual(matcher.name(for: "sip:4155550142@northwind.ariaroute.com"), "Priya Raman")
        XCTAssertNil(matcher.name(for: "415555014"))
        XCTAssertNil(matcher.name(for: "41"))
    }

    func testContactsWinOverHistory() {
        let contact = ContactEntry(name: "Front Desk", phoneNumbers: ["1000"], hasImage: false, thumbnailData: nil)
        let record = CallRecord(direction: .inbound, remoteUri: "1000", remoteName: "Reception",
                                startedAt: Date(), duration: 0, outcome: .missed)
        let matcher = ContactMatcher(contacts: [contact], history: [record])
        XCTAssertEqual(matcher.name(for: "1000"), "Front Desk")
    }

    func testHistoryMatchesOnlyVisibleCallersOnTheOutgoingLine() {
        let history = [
            CallRecord.missedCall(remoteUri: "sip:5550142@office.example", remoteName: "Private", onAnotherCall: true),
            CallRecord.missedCall(remoteUri: "sip:309@192.0.2.10", remoteName: "voice.example", onAnotherCall: false),
            CallRecord.missedCall(remoteUri: "sip:204@a.example", remoteName: "Ana", onAnotherCall: false),
        ]
        var second = CallRecord.missedCall(remoteUri: "sip:204@b.example", remoteName: "Pat", onAnotherCall: false)
        second.lineID = "b"
        let primary = ContactMatcher(contacts: [], history: [second] + history)
        XCTAssertNil(primary.name(for: "5550142"))
        XCTAssertNil(primary.name(for: "309"))
        XCTAssertEqual(primary.name(for: "204"), "Ana")
        let other = ContactMatcher(contacts: [], history: history + [second], lineID: "b")
        XCTAssertEqual(other.name(for: "204"), "Pat")
    }

    func testHistoryNamesFillGaps() {
        let matcher = ContactMatcher(contacts: [], history: FixtureData.history())
        XCTAssertEqual(matcher.name(for: "1023"), "Sam Patel")
        XCTAssertNil(matcher.name(for: "5035550111"), "a number with no name")
    }

    // MARK: Connection sheet

    func testEveryStateHasADetail() {
        for state in [ConnectionState.registered, .connecting, .offline, .error("x")] {
            XCTAssertFalse(ConnectionSheet.detail(for: state, device: "iPhone").isEmpty)
        }
    }
}

final class ConnectionSheetFormatTests: XCTestCase {
    func testHostAndPort() {
        XCTAssertEqual(ConnectionSheet.splitHostPort("gw1.push.ariaroute.com:443").host, "gw1.push.ariaroute.com")
        XCTAssertEqual(ConnectionSheet.splitHostPort("gw1.push.ariaroute.com:443").port, "443")
        XCTAssertNil(ConnectionSheet.splitHostPort("push.ariaroute.com").port)
        XCTAssertEqual(ConnectionSheet.splitHostPort("[2001:db8::1]:443").host, "[2001:db8::1]")
        XCTAssertNil(ConnectionSheet.splitHostPort("2001:db8::1").port)
        XCTAssertEqual(ConnectionSheet.splitHostPort("").host, "")
    }

    func testTransportLabel() {
        XCTAssertEqual(ConnectionSheet.transportLabel("TLS : 5061"), "TLS · 5061")
        XCTAssertEqual(ConnectionSheet.transportLabel("UDP"), "UDP")
    }
}
