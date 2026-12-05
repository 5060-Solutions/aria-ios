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

    override func setUp() async throws {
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
            sipInstance: { [unowned self] in self.instance })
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
        XCTAssertEqual(backend.reports.first?.report, WatchConnectedReport(deviceId: "w-1", connected: true))
    }

    func testReachabilityChangeReportsTheNewState() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        session.sessionState.isReachable = false
        await reporter.report()
        XCTAssertEqual(backend.reports.map(\.report.connected), [true, false])
    }

    func testTimerTickReportsAgain() async {
        backend.devices = [device("w-pair", kind: "watch")]
        let reporter = makeReporter()
        await reporter.report()
        await reporter.tick()
        XCTAssertEqual(backend.reports.count, 2)
        XCTAssertEqual(WatchConnectedReporter.reportInterval, 240)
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

    func testUnpairWithoutAKnownIdSendsNothing() async {
        store.deviceId = nil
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

    func testResolutionFallsBackToThePairResultId() {
        let two = [device("a", kind: "watch"), device("b", kind: "watch")]
        XCTAssertEqual(WatchConnectedRules.resolveWatchId(devices: two, storedId: "x"), "x")
        XCTAssertEqual(WatchConnectedRules.resolveWatchId(devices: [], storedId: "x"), "x")
        // A row whose id matches but is not a watch does not count.
        XCTAssertEqual(WatchConnectedRules.resolveWatchId(devices: [device("x", kind: "phone")], storedId: "x"), "x")
        XCTAssertNil(WatchConnectedRules.resolveWatchId(devices: [], storedId: nil))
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

    func testAnUnreadableDeviceListFallsBackToTheStoredIdWithoutCaching() async {
        backend.devicesError = URLError(.notConnectedToInternet)
        let reporter = makeReporter()
        await reporter.report()
        XCTAssertEqual(backend.reports.first?.report.deviceId, "w-pair")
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
}
