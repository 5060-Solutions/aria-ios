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
    }

    private final class FakeBackend: WatchConnectedBackend {
        var devices: [UserDevice] = []
        var devicesError: Error?
        var deviceReads = 0
        var reports: [(sipInstance: String, report: WatchConnectedReport)] = []
        var reportErrors: [Error] = []

        func devices() async throws -> [UserDevice] {
            deviceReads += 1
            if let devicesError { throw devicesError }
            return devices
        }

        func report(sipInstance: String, report: WatchConnectedReport) async throws {
            reports.append((sipInstance, report))
            if !reportErrors.isEmpty { throw reportErrors.removeFirst() }
        }
    }

    private var session: FakeSession!
    private var store: MemoryStore!
    private var backend: FakeBackend!
    private var signedIn = true
    private var instance: String? = "urn:uuid:phone"
    private var clock = Date(timeIntervalSince1970: 1_765_000_000)

    override func setUp() async throws {
        session = FakeSession()
        store = MemoryStore()
        backend = FakeBackend()
        signedIn = true
        instance = "urn:uuid:phone"
        clock = Date(timeIntervalSince1970: 1_765_000_000)
    }

    private func makeReporter() -> WatchConnectedReporter {
        WatchConnectedReporter(
            store: store, session: session, backend: backend,
            isSignedIn: { [unowned self] in self.signedIn },
            sipInstance: { [unowned self] in self.instance },
            now: { [unowned self] in self.clock })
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
        XCTAssertEqual(backend.reports.first?.report, WatchConnectedReport(deviceId: "w-1", connected: true, ageSecs: 0))
    }

    func testReachabilityChangeReportsTheNewState() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        session.sessionState.isReachable = false
        reporter.observe()
        await reporter.report()
        XCTAssertEqual(backend.reports.map(\.report.connected), [true, false])
    }

    func testTheReportIntervalIs30Seconds() {
        XCTAssertEqual(WatchConnectedReporter.reportInterval, 30)
    }

    func testTickWhileConnectedPostsConnectedTrue() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        clock.addTimeInterval(30)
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

    func testAgeSecsIsPresentAndClamped() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        reporter.observe()
        clock.addTimeInterval(45)
        await reporter.report()
        XCTAssertEqual(backend.reports.last?.report.ageSecs, 45)
        clock.addTimeInterval(75)
        await reporter.report()
        XCTAssertEqual(backend.reports.last?.report.ageSecs, 120)
        clock.addTimeInterval(500)
        await reporter.report()
        let age = backend.reports.last?.report.ageSecs
        XCTAssertNotNil(age)
        XCTAssertTrue((0...120).contains(age ?? -1))
    }

    func testAStaleObservationIsReadAgainSoTheAgeStaysSmall() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        reporter.observe()
        clock.addTimeInterval(600)
        await reporter.report()
        XCTAssertEqual(backend.reports.last?.report.ageSecs, 0)
    }

    func testATickThatFindsAChangeAfterRefreshingReportsFalseOnce() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        session.sessionState.isReachable = false
        clock.addTimeInterval(600)
        await reporter.tick()
        XCTAssertEqual(backend.reports.map(\.report.connected), [true, false])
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

        func report(sipInstance: String, report: WatchConnectedReport) async throws {
            reports.append(report)
            if holdNext {
                holdNext = false
                await withCheckedContinuation { held = $0 }
            } else {
                for _ in 0..<5 { await Task.yield() }
            }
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
            isSignedIn: { true }, sipInstance: { "urn:uuid:phone" })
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
