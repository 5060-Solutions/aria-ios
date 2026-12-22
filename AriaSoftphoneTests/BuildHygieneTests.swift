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

    func testForwardedCallsKeepTheirExtensionWithoutRepeatingTheProxyOrProvider() {
        let uri = "sip:204@192.0.2.10"
        for host in ["office.ariaroute.com", "phone.example.net:5061", "pbx.example.",
                     "192.0.2.9:5060", "[2001:db8::5]:5061", "trunk.example;transport=tcp"] {
            let update = CallManager.callUpdate(remoteUri: uri, remoteName: host)
            XCTAssertEqual(update.localizedCallerName, "204")
            XCTAssertEqual(update.remoteHandle?.value, uri)
            XCTAssertEqual(LocalNotifications.missedCallContent(remoteUri: uri, remoteName: host).body, "204")
            XCTAssertEqual(HoldReturnLabel.name(holdReturnName: host, callerName: "Pat", callerUri: uri), "Pat")
            let row = CallRecord.missedCall(remoteUri: uri, remoteName: host, onAnotherCall: false)
            XCTAssertEqual(row.callbackURI, uri)
            XCTAssertEqual(row.visibleNumber, "204")
            XCTAssertEqual(row.displayName, "204")
        }
        XCTAssertEqual(IncomingCaller("sip:voice.tenant.example").title, "Unknown caller")
        XCTAssertEqual(IncomingCaller("sip:[2001:db8::5]:5061").title, "Unknown caller")
    }

    func testPrivateCallsKeepConflictingNumbersOutOfRecentsAndCallbackActions() {
        for (uri, name) in [("anonymous@anonymous.invalid", "5550142"), ("sips:Restricted@office", "Ana"),
                            ("\"Private\" <sip:204@office>", "Pat Lee"), ("sip:204@office", "Withheld")] {
            let update = CallManager.callUpdate(remoteUri: uri, remoteName: name)
            XCTAssertEqual(update.localizedCallerName, "Unknown caller")
            XCTAssertNil(update.remoteHandle)
            let content = LocalNotifications.missedCallContent(
                remoteUri: uri, remoteName: name, onAnotherCall: true, lineLabel: "Sales")
            XCTAssertEqual(content.body, "Unknown caller")
            XCTAssertEqual(content.subtitle, "On Sales")
            XCTAssertNil(content.userInfo["remoteUri"])
            XCTAssertTrue(content.categoryIdentifier.isEmpty)
            XCTAssertTrue(LocalNotifications.isMissedCall(content))
            XCTAssertEqual(HoldReturnLabel.name(holdReturnName: "5550142", callerName: name, callerUri: uri),
                           "Unknown caller")
            let row = CallRecord.missedCall(remoteUri: uri, remoteName: name, onAnotherCall: true)
            XCTAssertEqual(row.displayName, "Unknown caller")
            XCTAssertEqual(row.shownName, "Unknown caller")
            XCTAssertNil(row.callbackURI)
            XCTAssertNil(row.visibleNumber)
            XCTAssertTrue(row.avatarName.isEmpty)
        }
    }

    @MainActor
    func testPrivatePushDoesNotRevealTheHeldPartyWhenTheAppUpdatesCallKit() throws {
        let manager = CallManager.shared
        var reports: [CXCallUpdate] = []
        manager.onIncomingReport = { reports.append($0) }
        defer {
            manager.onIncomingReport = nil
            manager.loadFixture(calls: [])
        }

        let token = "private-hold-\(UUID().uuidString)"
        let uri = "sip:204@office.example"
        manager.reportPushIncomingCall(
            uuid: UUID(), callToken: token, callerUri: uri, callerName: "Withheld",
            holdReturnId: "private-wait", holdReturnName: "5550142"
        ) { _ in }
        let update = try XCTUnwrap(reports.first)
        XCTAssertNil(update.remoteHandle)
        XCTAssertEqual(update.localizedCallerName, "They're back — Unknown caller")
        let call = try XCTUnwrap(manager.registry.call(callToken: token))
        XCTAssertEqual(call.remoteUri, uri)
        XCTAssertNil(call.callbackURI)
        XCTAssertEqual(call.shownName, "Unknown caller")
        XCTAssertTrue(call.avatarName.isEmpty)
        XCTAssertNil(call.holdReturnName)
        let record = CallRecord(call: call, outcome: .missed)
        XCTAssertNil(record.callbackURI)
        XCTAssertEqual(record.shownName, "Unknown caller")
    }

    func testANameWithoutANumberAndPunctuationArePreserved() {
        for name in ["Dr. María Lee", "R. J.", "J.R.", "Sales 2.0", "Tech Support", "303.555.0142"] {
            XCTAssertEqual(IncomingCaller("204@pbx", name: name).title, name)
            XCTAssertEqual(IncomingCaller("", name: name).title, name)
            XCTAssertNil(CallManager.callUpdate(remoteUri: "", remoteName: name).remoteHandle)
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
