import AriaKit
import Combine
import XCTest
@testable import AriaSoftphone

/// What the phone tells the watch about the calls in its Recents: the outcome
/// History shows for each PBX record it matched to one of its own calls.
@MainActor
final class WatchRecentOutcomesTests: XCTestCase {

    // MARK: - From History

    private func record(_ outcome: CallOutcome, direction: CallRecord.Direction = .inbound,
                        serverId: String?, onAnotherCall: Bool = false) -> CallRecord {
        var record = onAnotherCall
            ? CallRecord.missedCall(remoteUri: "200", remoteName: nil, onAnotherCall: true)
            : CallRecord(direction: direction, remoteUri: "200", remoteName: nil,
                         startedAt: Date(timeIntervalSince1970: 100), duration: 0, outcome: outcome)
        record.serverId = serverId
        return record
    }

    private func outcomes(_ records: [CallRecord]) -> [String: RecentOutcome] {
        WatchRecentOutcomes(records: records, tenantDomain: "acme.example.com", extensionNumber: "1001").outcomes
    }

    func testMatchedCallsCarryHistorysOutcome() {
        let records = [
            record(.answeredElsewhere, serverId: "cdr-1"),
            record(.missed, serverId: "cdr-2", onAnotherCall: true),
            record(.rejected, serverId: "cdr-3"),
        ]
        XCTAssertEqual(outcomes(records),
                       ["cdr-1": .answeredElsewhere, "cdr-2": .missedOnAnotherCall, "cdr-3": .declined])
    }

    /// Calls the PBX's record already labels the way History does are left
    /// to the record.
    func testOrdinaryCallsAreLeftToThePbxRecord() {
        let records = [
            record(.missed, serverId: "cdr-1"),
            record(.answered, serverId: "cdr-2"),
            record(.answered, direction: .outbound, serverId: "cdr-3"),
            record(.failed, serverId: "cdr-4"),
        ]
        XCTAssertEqual(outcomes(records), [:])
    }

    /// Not yet matched to a PBX record: the watch could only guess which
    /// record it is, so nothing is sent for it.
    func testUnmatchedCallsAreNotSent() {
        XCTAssertEqual(outcomes([record(.answeredElsewhere, serverId: nil)]), [:])
    }

    func testOutcomesNameTheAccount() {
        let sent = WatchRecentOutcomes(records: [], tenantDomain: "acme.example.com", extensionNumber: "1001")
        XCTAssertEqual(sent.tenantDomain, "acme.example.com")
        XCTAssertEqual(sent.extensionNumber, "1001")
    }

    func testOnlyTheNewestCallsAreSent() {
        var records = (0..<(WatchRecentOutcomes.recordLimit + 10)).map {
            record(.answeredElsewhere, serverId: "cdr-\($0)")
        }
        records.append(record(.answeredElsewhere, serverId: "cdr-old"))
        let sent = outcomes(records)
        XCTAssertEqual(sent.count, WatchRecentOutcomes.recordLimit)
        XCTAssertNil(sent["cdr-old"])
    }

    // MARK: - Sending

    private final class Link: WatchLink {
        var hasWatchApp = true
        var watchId: String? = "watch-1"
        var onMessage: (([String: Any]) -> Void)?
        var onStateChange: (() -> Void)?
        var onWatchChanged: (() -> Void)?
        var sessionState = WatchSessionState()
        var transfers: [[String: Any]] = []
        var replacing: [[String: Any]] = []

        func activate() {}
        func transfer(_ message: [String: Any]) { transfers.append(message) }
        func transferReplacingQueued(_ message: [String: Any]) {
            replacing.append(message)
            transfers.append(message)
        }
        func cancelPendingTransfers() {}
        func updateState(_ context: [String: Any]) throws {}
    }

    private final class MemoryStore: WatchPairingStore {
        var generation: Int64 = 0
        var deviceId: String?
        var paired = false
        var pending = false
        var notNowWatchId: String?
        var autoSetUp = false
        var installNotNow = false
        var failedWatchId: String?
        var announcesSetup = false
    }

    private var link: Link!
    private var store: MemoryStore!

    override func setUp() async throws {
        link = Link()
        store = MemoryStore()
    }

    private func makeController() -> WatchPairingController {
        let defaults = UserDefaults(suiteName: "WatchRecentOutcomesTests-\(UUID().uuidString)")!
        let settings = AccountSettings(
            username: "1001", domain: "acme.example.com", registrar: "sip.example.com", port: 0,
            transport: "", displayName: "Ada", apiUrl: "https://api.example.com", gatewayUrl: "",
            voicemailNumber: "")
        return WatchPairingController(
            link: link, store: store,
            account: { WatchPairingController.payload(for: settings, password: "pw", generation: $0) },
            removals: WatchRemovalQueue(
                store: PendingDeviceRemovals(defaults: defaults, key: "removals"),
                signedInAccount: { nil },
                backend: .init(signedIn: { _, _ in .removed }, captured: { _, _, _ in .removed }),
                after: { _, _ in }),
            now: { 1_765_000_000_000 })
    }

    private let sample = WatchRecentOutcomes(
        tenantDomain: "acme.example.com", extensionNumber: "1001", outcomes: ["cdr-1": .answeredElsewhere])

    private var sentOutcomes: [WatchRecentOutcomes] {
        link.transfers.compactMap(WatchRecentOutcomes.from(message:))
    }

    private func pairedController() throws -> WatchPairingController {
        let controller = makeController()
        controller.pair()
        controller.handle(try WatchPairResult(generation: store.generation, deviceId: "dev-w", error: nil).message())
        return controller
    }

    func testAPairedWatchIsSentTheOutcomes() throws {
        let controller = try pairedController()
        controller.shareRecentOutcomes(sample)
        XCTAssertEqual(sentOutcomes, [sample])
        XCTAssertEqual(link.replacing.count, 1, "a newer list replaces one still queued")
    }

    func testTheSameOutcomesAreNotSentTwice() throws {
        let controller = try pairedController()
        controller.shareRecentOutcomes(sample)
        controller.shareRecentOutcomes(sample)
        controller.refresh()
        XCTAssertEqual(sentOutcomes.count, 1)
    }

    func testNoWatchSetUpIsSentNothing() {
        let controller = makeController()
        controller.shareRecentOutcomes(sample)
        XCTAssertTrue(sentOutcomes.isEmpty)
    }

    func testOutcomesFollowTheSetUp() {
        let controller = makeController()
        controller.shareRecentOutcomes(sample)
        controller.pair()
        // The pair goes first: the watch files the outcomes under that account.
        XCTAssertEqual(link.transfers.first?["kind"] as? String, "pair")
        XCTAssertEqual(sentOutcomes, [sample])
    }

    func testANewSetUpIsSentTheOutcomesAgain() async throws {
        let controller = try pairedController()
        controller.shareRecentOutcomes(sample)
        await controller.unpair()
        controller.pair()
        XCTAssertEqual(sentOutcomes, [sample, sample])
    }

    func testHistoryChangesReachThePairedWatch() throws {
        let controller = try pairedController()
        let history = CallHistoryStore(fileURL: nil, records: [])
        controller.followHistory(history, account: {
            AccountSettings(username: "1001", domain: "acme.example.com", registrar: "", port: 0, transport: "",
                            displayName: "", apiUrl: "", gatewayUrl: "", voicemailNumber: "")
        })
        var answered = CallRecord(direction: .inbound, remoteUri: "200", remoteName: nil,
                                  startedAt: Date(), duration: 0, outcome: .answeredElsewhere)
        answered.serverId = "cdr-1"
        history.add(answered)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(sentOutcomes.last, sample)
    }
}
