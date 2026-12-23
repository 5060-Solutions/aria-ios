import AriaKit
import XCTest
@testable import AriaSoftphone

final class CallingAccountsTests: XCTestCase {
    private let primary = CallingAccount(
        id: "11111111-2222-3333-4444-555555555555", name: "Front desk", number: "1001",
        domain: "north.example", primary: true, status: .connected
    )
    private let other = CallingAccount(
        id: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", name: "Support", number: "2085",
        domain: "south.example", primary: false, status: .connected
    )

    func testRegistrationAndTokenEventsStayWithTheirEngine() {
        let changed = expectation(description: "secondary registration")
        let expired = expectation(description: "secondary token")
        let handler = SwiftEventHandler(line: .init(registration: { device, status in
            XCTAssertEqual(device, "secondary-device")
            XCTAssertEqual(status, "registered")
            changed.fulfill()
        }, renew: { expired.fulfill() }))
        handler.onRegistrationChanged(deviceId: "secondary-device", status: "registered", error: nil)
        handler.onAuthRequired()
        wait(for: [changed, expired], timeout: 1)
    }

    func testOnlyOneLineHasNoChooserOrExtraLabels() {
        var lines = CallingAccounts(lines: [primary])
        XCTAssertFalse(lines.multiple)
        XCTAssertNil(lines.address(for: nil))
        XCTAssertEqual(lines.recipient([:]), primary)
        lines.select(other.id)
        XCTAssertEqual(lines.outgoing, primary)
        lines.lines.append(other)
        XCTAssertTrue(lines.multiple)
        lines.select(other.id)
        XCTAssertEqual(lines.outgoing, other)
        lines.remove(other.id)
        XCTAssertFalse(lines.multiple)
        XCTAssertEqual(lines.outgoing, primary)
        XCTAssertNil(lines.recipient(["lineId": other.id]))
    }

    func testExplicitRecipientWinsEvenIfOutboundChangesAndUnknownNeverFallsBack() {
        var lines = CallingAccounts(lines: [primary, other])
        XCTAssertEqual(lines.recipient(["lineId": other.id.uppercased()]), other)
        lines.select(other.id)
        XCTAssertEqual(lines.recipient(["lineId": primary.id]), primary)
        XCTAssertNil(lines.recipient([:]))
        for bad: Any in [other.number, other.address, "", NSNull(), 23, UUID().uuidString] {
            XCTAssertNil(lines.recipient(["lineId": bad]))
            XCTAssertNil(CallingAccounts(lines: [primary]).recipient(["lineId": bad]))
        }
    }

    func testMatchingExtensionsAreDisambiguatedAndCallsKeepTheirOriginalLine() {
        let second = CallingAccount(id: other.id, name: "", number: primary.number,
                                    domain: other.domain, primary: false)
        var lines = CallingAccounts(lines: [primary, second])
        XCTAssertEqual(lines.shortLabel(primary), primary.address)
        XCTAssertEqual(lines.shortLabel(second), second.address)
        lines.select(second.id)
        var call = ActiveCall(uuid: UUID(), callToken: nil, remoteUri: "101", remoteName: nil,
                              direction: .outbound, state: .connecting)
        call.assignLine(lines.outboundID, accounts: lines)
        lines.select(nil)
        XCTAssertEqual(call.lineID, second.id)
        XCTAssertEqual(call.lineLabel, second.address)
        XCTAssertTrue(call.namedForCallKit(nil)?.contains(second.address) == true)
    }

    func testPublicCallbackKeepsDestinationButShowsTheExtensionAndShortLine() {
        let lines = CallingAccounts(lines: [primary, other])
        let target = "sip:204@office.example"
        var call = ActiveCall(uuid: UUID(), callToken: nil, remoteUri: target, remoteName: "office.example",
                              direction: .outbound, state: .connecting)
        call.assignLine(other.id, accounts: lines)
        XCTAssertEqual(call.callbackURI, target)
        XCTAssertEqual(call.displayName, "204")
        XCTAssertEqual(call.namedForCallKit(nil), "204 · Support · " + other.number)
        let row = CallRecord(direction: .outbound, remoteUri: target, remoteName: "office.example",
                             startedAt: Date(), duration: 0, outcome: .answered)
        XCTAssertEqual(row.displayName, "204")
        XCTAssertEqual(row.visibleNumber, "204")
        XCTAssertEqual(row.callbackURI, target)
    }

    func testIncomingCallUsesFriendlyLineNameEvenAfterTheOutgoingAccountChanges() {
        var lines = CallingAccounts(lines: [primary])
        XCTAssertNil(lines.incomingLabel(for: nil))
        lines.lines.append(other)
        XCTAssertNil(lines.incomingLabel(for: "removed"))
        var call = ActiveCall(uuid: UUID(), callToken: "ring", remoteUri: "1002@north.example",
                              remoteName: nil, direction: .inbound, state: .incoming)
        call.assignLine(other.id, accounts: lines)
        lines.select(other.id)
        lines.select(nil)
        XCTAssertEqual(call.lineID, other.id)
        XCTAssertEqual(call.lineLabel, "Support")
        XCTAssertEqual(call.namedForCallKit(nil), "1002 · On Support")
        XCTAssertEqual(call.namedForCallKit("Jo · Verified caller"), "Jo · Verified caller · On Support")
        XCTAssertEqual(call.remoteUri, "1002@north.example")
    }

    func testIdenticalLineNamesAndExtensionsNeverNeedAHostInAnAlert() {
        func secondary(_ name: String, _ number: String) -> CallingAccount {
            CallingAccount(id: other.id, name: name, number: number, domain: other.domain, primary: false)
        }
        var lines = CallingAccounts(lines: [primary, secondary("Front Desk", "2085")])
        XCTAssertEqual(lines.incomingLabel(for: nil), "1001")
        XCTAssertEqual(lines.incomingLabel(for: other.id), "2085")
        lines.lines[1] = secondary("2085@south.example", "2085")
        XCTAssertEqual(lines.incomingLabel(for: other.id), "2085")
        lines.lines[1] = secondary(" front desk ", "1001")
        lines.select(other.id)
        XCTAssertEqual(lines.incomingLabel(for: nil), "Line 1")
        XCTAssertEqual(lines.incomingLabel(for: other.id), "Line 2")
        XCTAssertEqual(lines.address(for: other.id), "1001@south.example")
    }

    func testIncomingTokenAndCallIDStayTogetherIncludingLateEndAndRejectEvents() {
        var index = CallLineBindings()
        XCTAssertTrue(index.bindIncoming(token: "one", to: other.id))
        XCTAssertTrue(index.bindIncoming(token: "one", to: other.id))
        XCTAssertEqual(index.route("one"), other.id)
        XCTAssertEqual(index.route("incoming-one"), other.id)
        XCTAssertFalse(index.bindIncoming(token: "one", to: nil))
        XCTAssertTrue(index.bindIncoming(token: "primary", to: nil))
        XCTAssertFalse(index.bindIncoming(token: "primary", to: other.id))
        XCTAssertTrue(index.bind("incoming-collision", to: nil))
        XCTAssertFalse(index.bindIncoming(token: "collision", to: other.id))
        XCTAssertNil(index.route("collision"))
        XCTAssertTrue(index.bind("active", to: other.id))
        index.finish(keys: ["one", "incoming-one", "one"])
        XCTAssertEqual(index.route("one"), other.id)
        for n in 0..<64 {
            let key = "later-\(n)"
            XCTAssertTrue(index.bind(key, to: other.id))
            index.finish(keys: [key])
        }
        XCTAssertNil(index.route("one"))
        XCTAssertNil(index.route("incoming-one"))
        XCTAssertEqual(index.route("active"), other.id)
    }

    func testOnlyMatchingOwnerCanRestoreAndInvalidLinesAreDropped() throws {
        let account = AccountSettings(
            username: other.number, domain: other.domain, registrar: "sip.example",
            port: 5061, transport: "tls", displayName: other.name, apiUrl: "https://api.example",
            gatewayUrl: "https://push.example", voicemailNumber: "*97"
        )
        let good = SavedCallingLine(id: other.id, account: account, password: "test", tenantID: "south", deviceID: "dev",
                                    gatewayToken: "gw", gatewayDeviceID: "id", pushToken: "push")
        let registration = AdditionalCallingLine.registration(for: good, push: "push")
        XCTAssertEqual(registration.pushToken, "push")
        XCTAssertNil(registration.alertToken)
        var saved = SavedCallingAccounts(owner: primary.id, lines: [good, good], selected: other.id)
        let value = try saved.encoded()
        XCTAssertFalse(value.lowercased().contains("jwt"))
        let restored = try XCTUnwrap(SavedCallingAccounts.load(owner: primary.id, value: value))
        XCTAssertEqual(restored.lines, [good])
        XCTAssertEqual(restored.selected, other.id)
        XCTAssertNil(SavedCallingAccounts.load(owner: other.id, value: value))
        XCTAssertNil(SavedCallingAccounts.load(owner: primary.id, value: "{"))
        saved.lines = [good]
        saved.lines[0].account.apiUrl = "http://api.example"
        let dropped = try XCTUnwrap(SavedCallingAccounts.load(owner: primary.id, value: try saved.encoded()))
        XCTAssertTrue(dropped.lines.isEmpty)
        XCTAssertNil(dropped.selected)

        saved.lines = [good]
        saved.lines[0].account.gatewayUrl = "http://push.example"
        let untrusted = try XCTUnwrap(SavedCallingAccounts.load(owner: primary.id, value: try saved.encoded()))
        XCTAssertTrue(untrusted.lines.isEmpty)
        XCTAssertNil(untrusted.selected)
    }

    func testHistoryAndWatchKeepMatchingExtensionsOnSeparateAccounts() throws {
        let first = CallRecord.missedCall(remoteUri: "sip:101@pbx", remoteName: nil, onAnotherCall: true)
        let before = try JSONEncoder().encode(first)
        XCTAssertNil(try JSONDecoder().decode(CallRecord.self, from: before).lineID)
        var second = first
        second.lineID = other.id
        second.serverId = "other-cdr"
        let restored = try JSONDecoder().decode(CallRecord.self, from: JSONEncoder().encode(second))
        XCTAssertEqual(restored.lineID, other.id)
        XCTAssertTrue(first.matches(server: first))
        XCTAssertFalse(restored.matches(server: first))
        let watch = WatchRecentOutcomes(records: [restored], tenantDomain: primary.domain, extensionNumber: primary.number)
        XCTAssertTrue(watch.outcomes.isEmpty)
    }

    func testTwoAccountsCanSwapButCannotMixOrTransferAcrossEngines() {
        func connected(_ key: String, route: String?, held: Bool) -> ActiveCall {
            var call = ActiveCall(uuid: UUID(), callToken: key, remoteUri: "101", remoteName: nil,
                                  direction: .inbound, state: .connected)
            call.lineID = route
            call.callId = "incoming-" + key
            call.connectedAt = Date()
            call.setHeld(held)
            return call
        }
        var registry = CallRegistry()
        let first = connected("alpha", route: nil, held: true)
        let next = connected("beta", route: other.id, held: false)
        registry.add(first)
        registry.add(next)
        XCTAssertTrue(registry.canSwap(active: next.uuid, held: first.uuid))
        XCTAssertNil(registry.mergePair)
        XCTAssertNil(registry.attendedTransferPair)
        XCTAssertEqual(CallRegistry.holdRequest(for: first.uuid, onHold: false, in: registry),
                       .swap(activeCallId: "incoming-beta", heldCallId: "incoming-alpha"))
        registry.modify(uuid: first.uuid) { $0.lineID = other.id }
        XCTAssertNotNil(registry.mergePair)
        XCTAssertNotNil(registry.attendedTransferPair)
    }

    func testSettingsOnlyAdvertiseOutboundSelectionWithAnotherAccount() {
        for multi in [false, true] {
            let menu = SettingsMenu(hasAccount: true, canEditPhoto: true, hasWatch: false,
                                    hasHold: false, hasTranscription: false, multiple: multi)
            XCTAssertEqual(menu.results(for: String(localized: "Add account")).first?.route.target, .addAccount)
            XCTAssertEqual(menu.results(for: String(localized: "Outgoing calls")).first?.route.target,
                           multi ? .outgoing : nil)
        }
    }
}
