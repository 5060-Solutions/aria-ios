import AriaKit
import XCTest
@testable import AriaSoftphone

/// The phone tells the PBX whether the paired watch is connected.
@MainActor
final class WatchConnectedReporterTests: XCTestCase {

    private final class FakeSession: WatchSessionStateProviding {
        var sessionState = WatchSessionState(
            isPaired: true, isWatchAppInstalled: true, isReachable: true, isActivated: true)
    }

    private final class MemoryStore: WatchPairingStore {
        var generation: Int64 = 1
        var deviceId: String? = "w-pair"
        var paired = true
        var pending = false
        var notNowWatchId: String?
        var autoSetUp = true
        var installNotNow = false
        var failedWatchId: String?
        var announcesSetup = false
    }

    private final class FakeBackend: WatchConnectedBackend {
        var devices: [UserDevice] = []
        var devicesError: Error?
        var deviceReads = 0
        var reports: [(sipInstance: String, report: WatchConnectedReport)] = []
        var reportErrors: [Error] = []
        var acks: [WatchConnectedAck?] = []
        /// When set, builds the ack from the report it answers (takes precedence over `acks`).
        var ackFor: ((WatchConnectedReport) -> WatchConnectedAck?)?

        func devices() async throws -> [UserDevice] {
            deviceReads += 1
            if let devicesError { throw devicesError }
            return devices
        }

        func report(sipInstance: String, report: WatchConnectedReport) async throws -> WatchConnectedAck? {
            reports.append((sipInstance, report))
            if !reportErrors.isEmpty { throw reportErrors.removeFirst() }
            if let ackFor { return ackFor(report) }
            return acks.isEmpty ? nil : acks.removeFirst()
        }
    }

    private var session: FakeSession!
    private var store: MemoryStore!
    private var backend: FakeBackend!
    private var signedIn = true
    private var instance: String? = "urn:uuid:phone"
    private var clock: Int64 = 1_765_000_000_000
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "WatchConnectedReporterTests.seq")!
        defaults.removePersistentDomain(forName: "WatchConnectedReporterTests.seq")
        clock = 1_765_000_000_000
        session = FakeSession()
        store = MemoryStore()
        backend = FakeBackend()
        signedIn = true
        instance = "urn:uuid:phone"
    }

    private func makeReporter() -> WatchConnectedReporter {
        WatchConnectedReporter(
            store: store, session: session, backend: backend,
            isSignedIn: { [unowned self] in self.signedIn },
            sipInstance: { [unowned self] in self.instance },
            seqStore: WatchReportSeqStore(defaults: defaults),
            nowMillis: { [unowned self] in self.clock })
    }

    private func device(_ id: String, kind: String?) -> UserDevice {
        UserDevice(registrationId: id, label: nil, userAgent: nil, transport: nil, online: true, kind: kind)
    }

    // MARK: Connected

    func testConnectedNeedsEveryPart() {
        let all = WatchSessionState(isPaired: true, isWatchAppInstalled: true, isReachable: true, isActivated: true)
        XCTAssertTrue(all.isConnected)
        var state = all; state.isReachable = false
        XCTAssertFalse(state.isConnected)
        state = all; state.isPaired = false
        XCTAssertFalse(state.isConnected)
        state = all; state.isWatchAppInstalled = false
        XCTAssertFalse(state.isConnected)
        state = all; state.isActivated = false
        XCTAssertFalse(state.isConnected)
    }

    // MARK: Reporting

    func testReportsConnectedWithThePhonesSipInstance() async {
        backend.devices = [device("w-1", kind: "watch")]
        store.deviceId = "w-1"
        await makeReporter().report()
        XCTAssertEqual(backend.reports.count, 1)
        XCTAssertEqual(backend.reports.first?.sipInstance, "urn:uuid:phone")
        XCTAssertEqual(
            backend.reports.first?.report,
            WatchConnectedReport(deviceId: "w-1", connected: true, ageSecs: 0, seq: 1_765_000_000_000))
    }

    func testTheReportIntervalIs30Seconds() {
        XCTAssertEqual(WatchConnectedReporter.reportInterval, 30)
    }

    func testTickWhileConnectedPostsConnectedTrue() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        await reporter.tick()
        XCTAssertEqual(backend.reports.map(\.report.connected), [true, true])
    }

    func testTickWhileNotConnectedPostsNothing() async {
        backend.devices = [device("w-pair", kind: "watch")]
        session.sessionState.isReachable = false
        let reporter = makeReporter()
        reporter.observe()
        await reporter.tick()
        XCTAssertTrue(backend.reports.isEmpty)
        XCTAssertEqual(backend.deviceReads, 0)
    }

    func testReachabilityChangeToFalsePostsFalseAtOnce() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        session.sessionState.isReachable = false
        reporter.observe()
        await reporter.report()
        XCTAssertEqual(backend.reports.map(\.report.connected), [true, false])
        await reporter.tick()
        XCTAssertEqual(backend.reports.count, 2, "Once false, ticks send nothing")
    }

    /// A drop WatchConnectivity never called back about: the tick reads the
    /// session live, so it never claims "connected" for the dead link.
    func testATickReadsTheSessionLiveAndPostsFalseOnceAfterASilentDrop() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        session.sessionState.isReachable = false
        await reporter.tick()
        XCTAssertEqual(backend.reports.map(\.report.connected), [true, false])
        await reporter.tick()
        XCTAssertEqual(backend.reports.count, 2, "Once false, ticks send nothing")
    }

    func testASilentDropBeforeAnyTrueReportPostsNothing() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        reporter.observe()
        session.sessionState.isReachable = false
        await reporter.tick()
        XCTAssertTrue(backend.reports.isEmpty)
    }

    func testADirectReportReadsTheSessionLive() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        reporter.observe()
        session.sessionState.isReachable = false
        await reporter.report()
        XCTAssertEqual(backend.reports.map(\.report.connected), [false])
        XCTAssertEqual(backend.reports.last?.report.ageSecs, 0)
    }

    func testEveryReportCarriesAnAgeOfZeroFromTheLiveRead() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        await reporter.tick()
        XCTAssertEqual(backend.reports.map(\.report.ageSecs), [0, 0])
    }

    func testBecameActiveReportsAndStartsTheTimer() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.becameActive()
        XCTAssertEqual(backend.reports.count, 1)
        XCTAssertTrue(reporter.isTimerRunning)
        reporter.resignedActive()
        XCTAssertFalse(reporter.isTimerRunning)
    }

    func testNothingWhenSignedOut() async {
        signedIn = false
        await makeReporter().report()
        XCTAssertTrue(backend.reports.isEmpty)
        XCTAssertEqual(backend.deviceReads, 0)
    }

    func testNothingWhenAriaHasNoPairedWatch() async {
        store.paired = false
        await makeReporter().report()
        XCTAssertTrue(backend.reports.isEmpty)
    }

    func testNothingWithoutAPhoneSipInstance() async {
        instance = nil
        await makeReporter().report()
        XCTAssertTrue(backend.reports.isEmpty)
    }

    // MARK: Sequence numbers

    func testTwoReportsInTheSameMillisecondGetIncreasingSeqs() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        await reporter.tick()
        XCTAssertEqual(backend.reports.map(\.report.seq), [1_765_000_000_000, 1_765_000_000_001])
    }

    func testTheCounterNeverGoesBackwardAcrossARelaunch() async {
        backend.devices = [device("w-pair", kind: "watch")]
        await makeReporter().report()
        let before = backend.reports.last!.report.seq
        // A relaunch: a new reporter and store on the same defaults, and a
        // clock that reads earlier than before.
        clock -= 60_000
        await makeReporter().report()
        XCTAssertEqual(backend.reports.count, 2)
        XCTAssertGreaterThan(backend.reports.last!.report.seq, before)
        XCTAssertEqual(WatchReportSeqStore(defaults: defaults).last, backend.reports.last!.report.seq)
    }

    func testTheSeqIsStoredBeforeTheRequestIsSent() async {
        backend.devices = [device("w-pair", kind: "watch")]
        backend.reportErrors = [URLError(.timedOut)]
        await makeReporter().report()
        // The request failed, but its seq is spent: a retry never reuses it.
        XCTAssertEqual(WatchReportSeqStore(defaults: defaults).last, backend.reports.first!.report.seq)
        await makeReporter().report()
        XCTAssertGreaterThan(backend.reports[1].report.seq, backend.reports[0].report.seq)
    }

    func testEveryReportCarriesASeqIncludingTheFinalFalse() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        await reporter.tick()
        await reporter.willUnpair()
        XCTAssertEqual(backend.reports.map(\.report.connected), [true, true, false])
        let seqs = backend.reports.map(\.report.seq)
        XCTAssertEqual(seqs, seqs.sorted())
        XCTAssertEqual(Set(seqs).count, 3)
        XCTAssertTrue(seqs.allSatisfy { $0 >= 1 && $0 <= WatchReportSeq.maximum })
    }

    func testAStaleIgnoredAnswerIsNotAnErrorAndKeepsTheCache() async {
        backend.devices = [device("w-1", kind: "watch")]
        let reporter = makeReporter()
        // The PBX holds a newer report: it answers 200 with its own state.
        backend.acks = [WatchConnectedAck(deviceId: "w-1", connected: false, reportedAt: nil,
                                          seq: 1_765_000_999_999)]
        await reporter.report()
        await reporter.report()
        XCTAssertEqual(backend.deviceReads, 1, "The cached id is kept")
        XCTAssertEqual(backend.reports.count, 2, "Nothing is retried")
        // The counter moves past the echoed seq, so the next report is accepted.
        XCTAssertGreaterThan(backend.reports[1].report.seq, 1_765_000_999_999)
    }

    /// The PBX ignored a `false` as stale and echoed `connected: true`. The
    /// reporter must trust that, so the watch leaving still sends a final false.
    func testAStaleFalseLeavesTheReporterBelievingThePbxHoldsTrue() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        backend.acks = [WatchConnectedAck(deviceId: "w-pair", connected: true, reportedAt: nil,
                                               seq: 1_765_000_999_999)]
        session.sessionState.isReachable = false
        await reporter.report()
        XCTAssertEqual(backend.reports.map(\.report.connected), [true, false])
        store.paired = false
        await reporter.report()
        XCTAssertEqual(backend.reports.map(\.report.connected), [true, false, false],
                       "A final false goes out because the PBX still holds true")
    }

    /// An ack that echoes the seq we sent is the normal accepted case: the
    /// sent value stands, whatever else the ack says.
    func testAMatchingSeqAckKeepsTheSentValue() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        backend.ackFor = { WatchConnectedAck(deviceId: "w-pair", connected: !$0.connected, reportedAt: nil, seq: $0.seq) }
        await reporter.report()
        session.sessionState.isReachable = false
        await reporter.report()
        XCTAssertEqual(backend.reports.map(\.report.connected), [true, false])
        store.paired = false
        await reporter.report()
        XCTAssertEqual(backend.reports.count, 2, "Already false: no final false")
    }

    // MARK: Unpair

    func testUnpairSendsOneFinalFalse() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        await reporter.willUnpair()
        XCTAssertEqual(backend.reports.map(\.report.connected), [true, false])
        XCTAssertEqual(backend.reports.last?.report.deviceId, "w-pair")
        // The store goes unpaired afterwards; nothing more is sent.
        store.paired = false
        await reporter.report()
        XCTAssertEqual(backend.reports.count, 2)
    }

    func testUnpairWithoutAResolvedWatchSendsNothing() async {
        await makeReporter().willUnpair()
        XCTAssertTrue(backend.reports.isEmpty)
    }

    func testWatchSigningItselfOutSendsFinalFalseOnce() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        store.paired = false
        await reporter.report()
        await reporter.report()
        XCTAssertEqual(backend.reports.map(\.report.connected), [true, false])
    }

    func testNoFinalFalseWhenSignedOut() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        signedIn = false
        await reporter.willUnpair()
        XCTAssertEqual(backend.reports.count, 1)
    }

    // MARK: Id resolution

    func testResolutionPrefersTheRowMatchingTheStoredId() {
        let rows = [device("a", kind: "watch"), device("b", kind: "watch"), device("p", kind: "phone")]
        XCTAssertEqual(WatchConnectedRules.resolveWatchId(devices: rows, storedId: "B"), "b")
    }

    func testResolutionFallsBackToTheSingleWatchRow() {
        let rows = [device("p", kind: "phone"), device("only", kind: "watch")]
        XCTAssertEqual(WatchConnectedRules.resolveWatchId(devices: rows, storedId: "gone"), "only")
        XCTAssertEqual(WatchConnectedRules.resolveWatchId(devices: rows, storedId: nil), "only")
    }

    func testResolutionNeverUsesThePairResultId() {
        let two = [device("a", kind: "watch"), device("b", kind: "watch")]
        XCTAssertNil(WatchConnectedRules.resolveWatchId(devices: two, storedId: "x"))
        XCTAssertNil(WatchConnectedRules.resolveWatchId(devices: [], storedId: "x"))
        // A row whose id matches but is not a watch does not count.
        XCTAssertNil(WatchConnectedRules.resolveWatchId(devices: [device("x", kind: "phone")], storedId: "x"))
        XCTAssertNil(WatchConnectedRules.resolveWatchId(devices: [device("x", kind: nil)], storedId: "x"))
        XCTAssertNil(WatchConnectedRules.resolveWatchId(devices: [], storedId: nil))
    }

    func testRowsWithoutAKindPostNothing() async {
        // Today's PBX lists no `kind`: no report, so its network evidence stays.
        backend.devices = [device("w-pair", kind: nil), device("other", kind: nil)]
        let reporter = makeReporter()
        await reporter.report()
        await reporter.willUnpair()
        XCTAssertTrue(backend.reports.isEmpty)
    }

    func testTheCacheFollowsTheStoredWatchId() async {
        backend.devices = [device("a", kind: "watch"), device("b", kind: "watch")]
        store.deviceId = "a"
        let reporter = makeReporter()
        await reporter.report()
        store.deviceId = "b"
        await reporter.report()
        XCTAssertEqual(backend.deviceReads, 2)
        XCTAssertEqual(backend.reports.map(\.report.deviceId), ["a", "b"])
    }

    func testTheResolvedIdIsCachedForThePairingGeneration() async {
        backend.devices = [device("w-1", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        await reporter.report()
        XCTAssertEqual(backend.deviceReads, 1)
        store.generation = 2
        await reporter.report()
        XCTAssertEqual(backend.deviceReads, 2)
    }

    func testAnUnreadableDeviceListSendsNothingAndIsNotCached() async {
        backend.devicesError = URLError(.notConnectedToInternet)
        let reporter = makeReporter()
        await reporter.report()
        XCTAssertTrue(backend.reports.isEmpty)
        await reporter.report()
        XCTAssertEqual(backend.deviceReads, 2)
    }

    func testA404ClearsTheCacheAndTheNextReportResolvesAgain() async {
        backend.devices = [device("old", kind: "watch")]
        store.deviceId = nil
        let reporter = makeReporter()
        backend.reportErrors = [WatchConnectedError.rejected(404)]
        await reporter.report()
        XCTAssertEqual(backend.reports.last?.report.deviceId, "old")
        backend.devices = [device("new", kind: "watch")]
        await reporter.report()
        XCTAssertEqual(backend.deviceReads, 2)
        XCTAssertEqual(backend.reports.last?.report.deviceId, "new")
    }

    func testAnotherFailureKeepsTheCache() async {
        backend.devices = [device("w-1", kind: "watch")]
        let reporter = makeReporter()
        backend.reportErrors = [URLError(.timedOut)]
        await reporter.report()
        await reporter.report()
        XCTAssertEqual(backend.deviceReads, 1)
        XCTAssertEqual(backend.reports.count, 2)
    }

    // MARK: Sign-out stops the timer

    func testTheTimerStopsOnSignOutAndRestartsOnSignIn() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.becameActive()
        XCTAssertTrue(reporter.isTimerRunning)
        signedIn = false
        await reporter.tick()
        XCTAssertFalse(reporter.isTimerRunning)
        signedIn = true
        await reporter.report()
        XCTAssertTrue(reporter.isTimerRunning)
        reporter.resignedActive()
        await reporter.report()
        XCTAssertFalse(reporter.isTimerRunning, "No timer while Aria is in the background")
    }

    // MARK: Unpair through the real controller

    private final class Link: WatchLink {
        var hasWatchApp = true
        var watchId: String? = "watch-1"
        var onMessage: (([String: Any]) -> Void)?
        var onStateChange: (() -> Void)?
        var onWatchChanged: (() -> Void)?
        var sessionState = WatchSessionState(
            isPaired: true, isWatchAppInstalled: true, isReachable: true, isActivated: true)
        func activate() {}
        func transfer(_ message: [String: Any]) {}
        func updateState(_ context: [String: Any]) throws {}
        func cancelPendingTransfers() {}
    }

    /// Each report takes a few hops to answer, like a network call; `holdNext`
    /// keeps the next one in flight until `release()`.
    @MainActor
    private final class SlowBackend: WatchConnectedBackend {
        var reports: [WatchConnectedReport] = []
        var holdNext = false
        private var held: CheckedContinuation<Void, Never>?

        func devices() async throws -> [UserDevice] {
            await Task.yield()
            return [UserDevice(registrationId: "w-1", label: nil, userAgent: nil, transport: nil, online: true,
                               kind: "watch")]
        }

        func report(sipInstance: String, report: WatchConnectedReport) async throws -> WatchConnectedAck? {
            reports.append(report)
            if holdNext {
                holdNext = false
                await withCheckedContinuation { held = $0 }
            } else {
                for _ in 0..<5 { await Task.yield() }
            }
            return nil
        }

        func release() {
            held?.resume()
            held = nil
        }
    }

    private func pairedController() -> (WatchPairingController, WatchConnectedReporter, SlowBackend) {
        store.deviceId = "w-1"
        let removals = WatchRemovalQueue(
            store: PendingDeviceRemovals(defaults: UserDefaults(suiteName: "WatchConnectedReporterTests")!, key: "r"),
            signedInAccount: { nil },
            backend: .init(signedIn: { _, _ in .removed }, captured: { _, _, _ in .removed }),
            after: { _, _ in })
        let controller = WatchPairingController(
            link: Link(), store: store, account: { _ in nil },
            removals: removals, now: { 1_765_000_000_000 })
        let slow = SlowBackend()
        let reporter = WatchConnectedReporter(
            store: store, session: controller, backend: slow,
            isSignedIn: { true }, sipInstance: { "urn:uuid:phone" },
            seqStore: WatchReportSeqStore(defaults: defaults), nowMillis: { [unowned self] in self.clock })
        reporter.attach(to: controller)
        return (controller, reporter, slow)
    }

    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    /// The report the unpair schedules must not POST "connected" after the
    /// final "false": the false is the last thing the PBX hears.
    func testUnpairEndsWithTheFinalFalse() async {
        let (controller, reporter, slow) = pairedController()
        await reporter.report()
        await settle()
        slow.reports = []
        await controller.unpair()
        await settle()
        withExtendedLifetime(reporter) {}
        XCTAssertEqual(slow.reports.map(\.connected), [false])
        XCTAssertEqual(slow.reports.last?.deviceId, "w-1")
        XCTAssertFalse(store.paired)
    }

    /// A report already in flight when the unpair starts finishes first; the
    /// final "false" goes after it.
    func testUnpairWaitsForAReportInFlight() async {
        let (controller, reporter, slow) = pairedController()
        await settle()
        slow.reports = []
        slow.holdNext = true
        let inFlight = Task { await reporter.report() }
        await settle()
        XCTAssertEqual(slow.reports.map(\.connected), [true])
        let unpairing = Task { await controller.unpair() }
        await settle()
        XCTAssertEqual(slow.reports.map(\.connected), [true], "The false waits for the report in flight")
        slow.release()
        await inFlight.value
        await unpairing.value
        await settle()
        XCTAssertEqual(slow.reports.map(\.connected), [true, false])
    }
}
