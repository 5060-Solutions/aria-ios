import AriaKit
import XCTest
@testable import AriaSoftphone

/// A ring turned away as busy because the user is already on a call. The PBX
/// cannot CANCEL a device that already answered busy, so the phone never
/// learns whether someone else took the call: it is filed as "Missed while on
/// another call", not as a plain missed call.
final class MissedOnAnotherCallTests: XCTestCase {
    private static let label = "Missed while on another call"

    func testABusyMissReadsMissedWhileOnAnotherCall() {
        let record = CallRecord.missedCall(remoteUri: "+15550001111", remoteName: "Ann Lee", onAnotherCall: true)
        XCTAssertTrue(record.isMissed, "still a missed call: red, and under Missed")
        XCTAssertEqual(record.outcome, .missed)
        XCTAssertEqual(record.summary, Self.label)
        XCTAssertEqual(record.directionSymbol, "phone.down")
    }

    func testAnOrdinaryMissStaysMissed() {
        let record = CallRecord.missedCall(remoteUri: "+15550001111", remoteName: nil, onAnotherCall: false)
        XCTAssertTrue(record.isMissed)
        XCTAssertEqual(record.summary, "Missed")
    }

    func testAnOlderStoredEntryDecodesAsAPlainMissedCall() throws {
        // A record saved before the field existed.
        let json = """
        [{"id":"6F1B9B7C-2B8D-4A57-9C0F-1E0B7E6B7A11","direction":"inbound","remoteUri":"+15550001111",
          "startedAt":"2026-12-01T10:00:00Z","duration":0,"outcome":"missed"}]
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try XCTUnwrap(decoder.decode([CallRecord].self, from: Data(json.utf8)).first)
        XCTAssertTrue(record.isMissed)
        XCTAssertFalse(record.isMissedOnAnotherCall)
        XCTAssertEqual(record.summary, "Missed")
    }

    func testTheLabelSurvivesASaveAndReload() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissedOnAnotherCallTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")
        let store = CallHistoryStore(fileURL: url)
        // Whole seconds: the file keeps ISO 8601 dates without fractions.
        let at = Date(timeIntervalSince1970: 1_765_000_000)
        store.add(CallRecord.missedCall(remoteUri: "101", remoteName: nil, onAnotherCall: true, at: at))
        store.add(CallRecord.missedCall(remoteUri: "102", remoteName: nil, onAnotherCall: false, at: at))
        let reloaded = CallHistoryStore(fileURL: url).records
        XCTAssertEqual(reloaded.map(\.isMissedOnAnotherCall), [false, true])
        XCTAssertEqual(reloaded, store.records)
    }

    func testAPlainMissIsStoredWithoutTheNewField() throws {
        let encoder = JSONEncoder()
        let plain = try encoder.encode(CallRecord.missedCall(remoteUri: "101", remoteName: nil, onAnotherCall: false))
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("OnAnotherCall"))
    }

    func testTheServerMatchKeepsTheLabel() {
        let local = CallRecord.missedCall(remoteUri: "+15550001111", remoteName: nil, onAnotherCall: true,
                                          at: Date(timeIntervalSince1970: 1_765_000_000))
        let server = PbxApiClient.ServerCall(
            id: "cdr-1", direction: "inbound", fromUri: "sip:+15550001111@pbx", toUri: "sip:1001@pbx",
            fromNumber: "+15550001111", fromName: nil, toNumber: "1001", toName: nil,
            disposition: "no_answer", startedAt: Date(timeIntervalSince1970: 1_765_000_005),
            answeredAt: nil, endedAt: nil, durationSecs: 0
        )
        let merged = CallHistoryStore.merge(local: [local], server: [server], ownExtension: "1001")
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.serverId, "cdr-1")
        XCTAssertEqual(merged.first?.summary, Self.label)
    }

    func testTheNotificationSaysSo() {
        let busy = LocalNotifications.missedCallContent(remoteUri: "101", remoteName: "Ana", onAnotherCall: true)
        XCTAssertEqual(busy.title, Self.label)
        XCTAssertEqual(busy.body, "Ana (101)")
        XCTAssertEqual(busy.categoryIdentifier, LocalNotifications.missedCallCategory)
        XCTAssertEqual(LocalNotifications.missedCallContent(remoteUri: "101", remoteName: "Ana").title, "Missed call")
    }

    func testTheLabelIsTranslated() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../AriaSoftphone/Resources/Localizable.xcstrings").standardized
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let entry = try XCTUnwrap((root["strings"] as? [String: Any])?[Self.label] as? [String: Any])
        let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any])
        let values = localizations.compactMapValues {
            (($0 as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        XCTAssertEqual(values, [
            "de": "Verpasst während eines anderen Anrufs",
            "es": "Perdida durante otra llamada",
            "fr": "Manqué pendant un autre appel",
        ])
    }

    /// The `.busy` path itself: a third ring while two calls are up is
    /// turned away and filed with the label.
    @MainActor
    func testABusyRingIsFiledMissedWhileOnAnotherCall() {
        let manager = CallManager.shared
        let uri = "+1555\(UUID().uuidString)"
        var first = ActiveCall(uuid: UUID(), callToken: "tok-busy-1", remoteUri: "+15550000001", remoteName: nil,
                               direction: .inbound, state: .connected)
        first.connectedAt = Date()
        var second = ActiveCall(uuid: UUID(), callToken: "tok-busy-2", remoteUri: "+15550000002", remoteName: nil,
                                direction: .outbound, state: .connected)
        second.connectedAt = Date()
        manager.loadFixture(calls: [first, second])
        defer { manager.loadFixture(calls: []) }

        let done = expectation(description: "turned away")
        manager.reportPushIncomingCall(
            uuid: UUID(), callToken: "tok-busy-\(uri)", callerUri: uri, callerName: "Ann Lee"
        ) { error in
            XCTAssertEqual(error as? CallManagerError, .busy)
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        let filed = CallHistoryStore.shared.records.filter { $0.remoteUri == uri }
        XCTAssertEqual(filed.count, 1)
        XCTAssertEqual(filed.first?.outcome, .missed)
        XCTAssertEqual(filed.first?.summary, Self.label)
    }
    /// Turns a ring away busy next to `calls` and returns what was filed.
    @MainActor
    private func turnAway(beside calls: [ActiveCall]) -> [CallRecord] {
        let manager = CallManager.shared
        let uri = "+1555\(UUID().uuidString)"
        manager.loadFixture(calls: calls)
        defer { manager.loadFixture(calls: []) }
        let done = expectation(description: "turned away")
        manager.reportPushIncomingCall(
            uuid: UUID(), callToken: "tok-away-\(uri)", callerUri: uri, callerName: "Ann Lee"
        ) { error in
            XCTAssertEqual(error as? CallManagerError, .busy)
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        return CallHistoryStore.shared.records.filter { $0.remoteUri == uri }
    }

    /// Two calls ringing in at once (two callers, a hunt group): the user is
    /// on no call, so the second is a plain missed call.
    @MainActor
    func testARingTurnedAwayWhileAnotherOnlyRingsInIsAPlainMiss() {
        let ringing = ActiveCall(uuid: UUID(), callToken: "tok-ring-\(UUID().uuidString)", remoteUri: "+15550000003",
                                 remoteName: nil, direction: .inbound, state: .incoming)
        let filed = turnAway(beside: [ringing])
        XCTAssertEqual(filed.count, 1)
        XCTAssertEqual(filed.first?.outcome, .missed)
        XCTAssertEqual(filed.first?.summary, "Missed")
        XCTAssertNil(filed.first?.missedOnAnotherCall)
    }

    /// A ring while the user is placing a call (dialing, or ringing out):
    /// they are on another call.
    @MainActor
    func testARingTurnedAwayWhilePlacingACallIsMissedWhileOnAnotherCall() {
        for ringingOut in [false, true] {
            var placing = ActiveCall(uuid: UUID(), callToken: nil, remoteUri: "+15550000004", remoteName: nil,
                                     direction: .outbound, state: .connecting)
            placing.isRinging = ringingOut
            let filed = turnAway(beside: [placing])
            XCTAssertEqual(filed.count, 1)
            XCTAssertEqual(filed.first?.summary, Self.label, ringingOut ? "ringing out" : "dialing")
        }
    }
}
