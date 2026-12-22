import CallKit
import XCTest
@testable import AriaSoftphone

final class AppVersionTests: XCTestCase {
    func testVersionAndBuild() {
        XCTAssertEqual(AppVersion.describe(["CFBundleShortVersionString": "1.2.0", "CFBundleVersion": "42"]), "1.2.0 (42)")
    }

    func testMissingBuild() {
        XCTAssertEqual(AppVersion.describe(["CFBundleShortVersionString": "1.2.0"]), "1.2.0")
    }

    func testBundleCarriesBuildSettingVersion() {
        // Info.plist takes the version from MARKETING_VERSION; an unexpanded
        // variable would mean the build setting is not applied.
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        XCTAssertFalse(version.isEmpty)
        XCTAssertFalse(version.contains("$("))
        XCTAssertEqual(Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String, "Aria")
    }
}

final class DialStringTests: XCTestCase {
    func testFormattedNumber() {
        XCTAssertEqual(DialString.pasteable(" +1 (720) 555-0100 "), "+17205550100")
    }

    func testPlusOnlyLeading() {
        XCTAssertEqual(DialString.pasteable("12+34"), "1234")
    }

    func testKeepsStarAndHash() {
        XCTAssertEqual(DialString.pasteable("*97#123"), "*97#123")
    }

    func testTooShortOrText() {
        XCTAssertNil(DialString.pasteable("hello"))
        XCTAssertNil(DialString.pasteable("12"))
    }
}

final class MissedCallNotificationTests: XCTestCase {
    func testInboundPresentationDoesNotChangeCallbackOrRoutingInformation() {
        let uri = "SIPS:101@north.example:5061;transport=tls"
        for name: String? in [nil, "", "101", "sip:101@north.example", "101@north.example",
                              "NORTH.EXAMPLE", "north.example:5061", " <sip:101@north.example> "] {
            let content = LocalNotifications.missedCallContent(remoteUri: uri, remoteName: name)
            XCTAssertEqual(content.body, "101")
            XCTAssertTrue(content.subtitle.isEmpty)
            XCTAssertEqual(content.userInfo["remoteUri"] as? String, uri)
            let update = CallManager.callUpdate(remoteUri: uri, remoteName: name)
            XCTAssertEqual(update.localizedCallerName, "101")
            XCTAssertEqual(update.remoteHandle?.value, uri)
        }
        XCTAssertEqual(CallManager.callUpdate(remoteUri: uri, remoteName: nil, incoming: false).localizedCallerName, uri)
    }

    func testAddressInTheDisplayNameAndMissedWhileBusy() {
        let uri = "sip:1002@tenant.example"
        let content = LocalNotifications.missedCallContent(
            remoteUri: uri, remoteName: "\"Zoë\" <sip:1002@tenant.example>",
            onAnotherCall: true, lineLabel: "Support")
        XCTAssertEqual(content.body, "Zoë (1002)")
        XCTAssertEqual(content.subtitle, "On Support")
        XCTAssertEqual(content.title, "Missed while on another call")
        XCTAssertEqual(content.userInfo["remoteUri"] as? String, uri)
        XCTAssertEqual(HoldReturnLabel.name(holdReturnName: nil, callerName: nil, callerUri: uri), "1002")
        XCTAssertEqual(IncomingCaller("tel:101;phone-context=pbx.example").title, "101")
        XCTAssertEqual(IncomingCaller("\"Pat\" <sips:203@tenant.example>;tag=abc").title, "203")
    }

    func testNumbersAreNotRepeatedAndPrivateCallsCannotExposeTheHiddenNumber() {
        let number = "+14155550142"
        let missed = LocalNotifications.missedCallContent(remoteUri: "\(number)@one.example", remoteName: "+1 415 555 0142")
        XCTAssertEqual(missed.body, DialFormatter.format(number))
        for (uri, name) in [("anonymous@anonymous.invalid", "Anonymous"), ("sip:1002@office", "Private"),
                            ("@tenant.example", ""), ("sip:unknown@tenant.example", "unknown@tenant.example")] {
            let missed = LocalNotifications.missedCallContent(remoteUri: uri, remoteName: name)
            XCTAssertEqual(missed.body, "Unknown caller")
            XCTAssertEqual(CallManager.callUpdate(remoteUri: uri, remoteName: name).localizedCallerName, "Unknown caller")
        }
    }

    func testNameAndNumber() {
        let content = LocalNotifications.missedCallContent(remoteUri: "101", remoteName: "Ana")
        XCTAssertEqual(content.body, "Ana (101)")
        XCTAssertEqual(content.categoryIdentifier, LocalNotifications.missedCallCategory)
    }

    func testNumberOnly() {
        XCTAssertEqual(LocalNotifications.missedCallContent(remoteUri: "101", remoteName: nil).body, "101")
        XCTAssertEqual(LocalNotifications.missedCallContent(remoteUri: "101", remoteName: "101").body, "101")
    }
}
