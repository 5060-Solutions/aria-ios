import AriaKit
import XCTest
import CoreBluetooth
import Combine
@testable import AriaSoftphone

// The Bluetooth proximity contract (docs/ble-proximity.md in aria-cloud-pbx),
// with no radio: the wire format, the sighting buffer, the report policy, the
// scanner and its gating, against a fake central and a fake clock.

/// A central that records what it was asked and lets a test play advertisements.
final class FakeBleCentral: BleCentral {
    var onAdvertisement: ((BleAdvertisement) -> Void)?
    var onWake: (() -> Void)?
    var onPermission: ((BlePermission) -> Void)?
    private(set) var scans: [Bool] = []
    private(set) var stops = 0
    private(set) var isScanning = false

    func startScan(allowDuplicates: Bool) { scans.append(allowDuplicates); isScanning = true }
    func stopScan() { stops += 1; isScanning = false }

    func hear(token: String, rssi: Int = -60) {
        let bytes = [UInt8(1)] + stride(from: 0, to: token.count, by: 2).map {
            UInt8(token[token.index(token.startIndex, offsetBy: $0)..<token.index(token.startIndex, offsetBy: $0 + 2)], radix: 16)!
        }
        onAdvertisement?(BleAdvertisement(serviceData: [BleContract.serviceUUID: Data(bytes)], serviceUUIDs: [BleContract.serviceUUID], rssi: rssi))
    }
}

final class FakeCancellable: BleCancellable {
    private(set) var cancelled = false
    func cancel() { cancelled = true }
}

/// A clock and a scheduler a test advances by hand.
final class FakeTime {
    var now: TimeInterval = 1000
    private var timers: [(due: TimeInterval, action: () -> Void, handle: FakeCancellable)] = []

    func schedule(_ delay: TimeInterval, _ action: @escaping () -> Void) -> BleCancellable {
        let handle = FakeCancellable()
        timers.append((now + delay, action, handle))
        return handle
    }

    /// Moves time forward, running timers that fall due, in order.
    func advance(_ seconds: TimeInterval) {
        let target = now + seconds
        while let next = timers.filter({ !$0.handle.cancelled && $0.due <= target }).min(by: { $0.due < $1.due }) {
            now = max(now, next.due)
            timers.removeAll { $0.handle === next.handle }
            next.action()
        }
        now = target
    }

    var pendingTimers: Int { timers.filter { !$0.handle.cancelled }.count }
}

final class BleContractTests: XCTestCase {
    private let token = "00112233445566778899aabb"

    func testTheServiceUUIDIsTheContractsAndGoesOutLittleEndianOnTheAir() {
        XCTAssertEqual(BleContract.serviceUUIDString, "a642376b-8d80-4796-94ab-c41817c6e2b7")
        XCTAssertEqual(BleContract.serviceUUID, CBUUID(string: "A642376B-8D80-4796-94AB-C41817C6E2B7"))
        // CBUUID.data is big-endian; the contract's on-air bytes are the reverse.
        XCTAssertEqual([UInt8](BleContract.serviceUUID.data).reversed().map { String(format: "%02x", $0) }.joined(),
                       "b7e2c61718c4ab949647808d6b3742a6")
    }

    func testAVersion1PayloadGivesItsTokenAsLowercaseHex() {
        let payload = Data([0x01, 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb])
        XCTAssertEqual(BleContract.token(fromServiceData: payload), token)
        let upper = Data([0x01, 0xAB, 0xCD, 0xEF, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(BleContract.token(fromServiceData: upper), "abcdef000000000000000000")
    }

    func testAPayloadOfAnotherVersionOrLengthIsIgnored() {
        var future = Data([0x02]); future.append(Data(repeating: 7, count: 12))
        XCTAssertNil(BleContract.token(fromServiceData: future))
        XCTAssertNil(BleContract.token(fromServiceData: Data([0x01]) + Data(repeating: 7, count: 11)), "12 bytes")
        XCTAssertNil(BleContract.token(fromServiceData: Data([0x01]) + Data(repeating: 7, count: 13)), "14 bytes")
        XCTAssertNil(BleContract.token(fromServiceData: Data()))
        XCTAssertNil(BleContract.token(fromServiceData: Data(repeating: 0, count: 13)), "version 0")
    }

    func testATokenUUIDGivesTheSameTokenAsTheServiceData() throws {
        // The contract's example.
        let uuid = CBUUID(string: "01001122-3344-5566-7788-99aabb000000")
        XCTAssertEqual(BleContract.token(fromTokenUUID: uuid), token)
        let data = Data([0x01, 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb])
        XCTAssertEqual(BleContract.token(fromServiceData: data), BleContract.token(fromTokenUUID: uuid))
    }

    func testOnlyAVersion1UUIDWithTheZeroMarkerIsATokenUUID() {
        XCTAssertNil(BleContract.token(fromTokenUUID: CBUUID(string: "02001122-3344-5566-7788-99aabb000000")), "version")
        XCTAssertNil(BleContract.token(fromTokenUUID: CBUUID(string: "01001122-3344-5566-7788-99aabb000001")), "marker")
        XCTAssertNil(BleContract.token(fromTokenUUID: BleContract.serviceUUID), "the fixed UUID is not a token")
        XCTAssertNil(BleContract.token(fromTokenUUID: CBUUID(string: "180D")), "a 16-bit service")
    }

    func testServiceDataIsReadFirstThenTheUUIDList() {
        let fromData = Data([0x01]) + Data(repeating: 0xaa, count: 12)
        let viaUUID = CBUUID(string: "01001122-3344-5566-7788-99aabb000000")
        XCTAssertEqual(
            BleContract.token(serviceData: [BleContract.serviceUUID: fromData], serviceUUIDs: [BleContract.serviceUUID, viaUUID]),
            String(repeating: "aa", count: 12), "service data wins"
        )
        XCTAssertEqual(
            BleContract.token(serviceData: [:], serviceUUIDs: [BleContract.serviceUUID, viaUUID]), token,
            "no service data: the token UUID, which sits beside the fixed one"
        )
        XCTAssertEqual(
            BleContract.token(serviceData: [BleContract.serviceUUID: Data([2, 1])], serviceUUIDs: [viaUUID]), token,
            "an unusable payload falls back to the UUID form"
        )
        XCTAssertNil(BleContract.token(serviceData: [:], serviceUUIDs: [BleContract.serviceUUID]))
        XCTAssertNil(BleContract.token(serviceData: [CBUUID(string: "180D"): fromData], serviceUUIDs: []), "data under another UUID")
    }
}

final class BleSightingBufferTests: XCTestCase {
    func testAgeIsWholeSecondsSinceLastHeardAndRssiTheStrongest() {
        var buffer = BleSightingBuffer()
        XCTAssertTrue(buffer.record(token: "a", rssi: -70, at: 100))
        XCTAssertFalse(buffer.record(token: "a", rssi: -55, at: 103))
        XCTAssertFalse(buffer.record(token: "a", rssi: -80, at: 104.9))
        XCTAssertEqual(buffer.report(now: 112.5), [BleSighting(token: "a", ageSecs: 7, rssi: -55)])
    }

    func testAnUnavailableSignalIsLeftOut() {
        var buffer = BleSightingBuffer()
        buffer.record(token: "a", rssi: 127, at: 0)
        XCTAssertEqual(buffer.report(now: 0), [BleSighting(token: "a", ageSecs: 0, rssi: nil)])
    }

    func testATokenIsForgottenAfter120SecondsAndNeverReportedOlder() {
        var buffer = BleSightingBuffer()
        buffer.record(token: "a", rssi: nil, at: 0)
        XCTAssertEqual(buffer.report(now: 120).map(\.ageSecs), [120], "120 is still allowed")
        XCTAssertEqual(buffer.report(now: 120.9).map(\.ageSecs), [], "past 120 whole seconds it is not sent")
        buffer.prune(now: 121)
        XCTAssertTrue(buffer.isEmpty)
    }

    func testAForgottenTokenHeardAgainIsNewAgain() {
        var buffer = BleSightingBuffer()
        XCTAssertTrue(buffer.record(token: "a", rssi: nil, at: 0))
        XCTAssertTrue(buffer.record(token: "a", rssi: nil, at: 200), "lost, then heard again")
    }

    func testARotationIsTwoUnrelatedEntries() {
        var buffer = BleSightingBuffer()
        buffer.record(token: "old", rssi: -60, at: 0)
        XCTAssertTrue(buffer.record(token: "new", rssi: -60, at: 5), "the next token is new, not joined to the last")
        XCTAssertEqual(Set(buffer.report(now: 6).map(\.token)), ["old", "new"])
    }

    func testAReportHoldsAtMost32TheFreshestFirst() {
        var buffer = BleSightingBuffer()
        for i in 0..<40 { buffer.record(token: String(format: "%024x", i), rssi: -50, at: Double(i)) }
        let report = buffer.report(now: 50)
        XCTAssertEqual(report.count, 32)
        XCTAssertEqual(report.first?.ageSecs, 11, "the newest first")
        XCTAssertEqual(report.last?.ageSecs, 42)
        XCTAssertTrue(report.allSatisfy { $0.ageSecs <= 120 })
    }

    func testClearForgetsEverything() {
        var buffer = BleSightingBuffer()
        buffer.record(token: "a", rssi: nil, at: 0)
        buffer.clear()
        XCTAssertTrue(buffer.isEmpty)
    }
}

final class BleReportPolicyTests: XCTestCase {
    func testANewTokenIsReportedAtOnce() {
        var policy = BleReportPolicy()
        policy.noteSighting(isNew: true)
        XCTAssertTrue(policy.isDue(now: 0, mode: .foreground))
    }

    func testNeverTwiceWithin10Seconds() {
        var policy = BleReportPolicy()
        policy.noteSighting(isNew: true)
        policy.didReport(at: 100)
        policy.noteSighting(isNew: true)
        for mode in [BleMode.foreground, .call, .background] {
            XCTAssertFalse(policy.isDue(now: 109.9, mode: mode), "\(mode)")
        }
        XCTAssertTrue(policy.isDue(now: 110, mode: .foreground))
        XCTAssertEqual(policy.delayUntilAllowed(now: 104) ?? 0, 6, accuracy: 0.001)
    }

    func testForegroundReportsAgainEvery20SecondsWhileHeard() {
        var policy = BleReportPolicy()
        policy.noteSighting(isNew: true)
        policy.didReport(at: 0)
        policy.noteSighting(isNew: false)
        XCTAssertFalse(policy.isDue(now: 19, mode: .foreground))
        XCTAssertTrue(policy.isDue(now: 20, mode: .foreground))
    }

    func testAnActiveCallReportsOncePerRestartAndAtLeastEvery60() {
        var policy = BleReportPolicy()
        policy.noteSighting(isNew: true)
        policy.didReport(at: 0)
        policy.noteSighting(isNew: false)
        XCTAssertFalse(policy.isDue(now: 30, mode: .call), "duplicates alone do not count here")
        policy.noteRestart()
        XCTAssertFalse(policy.isDue(now: 30, mode: .call), "the restart has produced nothing yet")
        policy.noteSighting(isNew: false)
        XCTAssertTrue(policy.isDue(now: 30, mode: .call), "the restart's first results")
        policy.didReport(at: 30)
        policy.noteSighting(isNew: false)
        XCTAssertFalse(policy.isDue(now: 80, mode: .call))
        XCTAssertTrue(policy.isDue(now: 90, mode: .call), "at least every 60 s")
    }

    func testTheBackgroundReportsOncePerWake() {
        var policy = BleReportPolicy()
        policy.noteSighting(isNew: true)
        policy.didReport(at: 0)
        policy.noteSighting(isNew: false)
        XCTAssertFalse(policy.isDue(now: 15, mode: .background))
        policy.noteRestart()
        policy.noteSighting(isNew: false)
        XCTAssertTrue(policy.isDue(now: 15, mode: .background))
        policy.didReport(at: 15)
        policy.noteSighting(isNew: false)
        XCTAssertFalse(policy.isDue(now: 30, mode: .background), "once per wake")
    }
}

final class BleReportFailureTests: XCTestCase {
    func testAFailedReportKeepsTheNewTokenFlagSoItIsSentAgain() {
        var policy = BleReportPolicy()
        policy.noteSighting(isNew: true)
        policy.didReport(at: 100)
        XCTAssertFalse(policy.isDue(now: 111, mode: .foreground), "sent, nothing pending")
        policy.reportFailed()
        XCTAssertFalse(policy.isDue(now: 105, mode: .foreground), "the 10 second floor still holds")
        XCTAssertTrue(policy.isDue(now: 111, mode: .background), "a lost new-token report is due again")
    }

    func testAFailedReportKeepsTheFreshBatchFlag() {
        var policy = BleReportPolicy()
        policy.noteRestart()
        policy.noteSighting(isNew: false)
        policy.didReport(at: 100)
        policy.reportFailed()
        XCTAssertTrue(policy.isDue(now: 111, mode: .call))
    }

    func testASuccessfulReportIsNotRestoredByALaterFailureCall() {
        var policy = BleReportPolicy()
        policy.noteSighting(isNew: true)
        policy.didReport(at: 100)
        policy.reportFailed()
        policy.didReport(at: 111)
        XCTAssertFalse(policy.isDue(now: 125, mode: .background))
    }
}

final class BleScannerTests: XCTestCase {
    private let a = "00112233445566778899aabb"
    private let b = "ffeeddccbbaa998877665544"

    private func make() -> (BleScanner, FakeBleCentral, FakeTime, Reports) {
        let central = FakeBleCentral()
        let time = FakeTime()
        let reports = Reports()
        let scanner = BleScanner(makeCentral: { central }, clock: { time.now }, schedule: { time.schedule($0, $1) })
        scanner.onReport = { reports.all.append($0) }
        return (scanner, central, time, reports)
    }

    final class Reports { var all: [[BleSighting]] = [] }

    func testNothingIsCreatedUntilItIsStarted() {
        var created = 0
        let scanner = BleScanner(makeCentral: { created += 1; return FakeBleCentral() })
        XCTAssertEqual(created, 0, "creating the radio is what asks for permission")
        XCTAssertFalse(scanner.hasCentral)
        scanner.stop()
        XCTAssertEqual(created, 0, "stopping a scanner never started does not create it either")
    }

    func testForegroundScansWithDuplicatesAndReportsAFirstSightingAtOnce() {
        let (scanner, central, time, reports) = make()
        scanner.start(mode: .foreground)
        XCTAssertEqual(central.scans, [true])
        central.hear(token: a)
        XCTAssertEqual(reports.all, [[BleSighting(token: a, ageSecs: 0, rssi: -60)]])
        time.advance(1)
        central.hear(token: a)
        XCTAssertEqual(reports.all.count, 1, "the same token a second later is not news")
    }

    func testForegroundReportsAgainEvery20SecondsAndCarriesTheAge() {
        let (scanner, central, time, reports) = make()
        scanner.start(mode: .foreground)
        central.hear(token: a)
        for _ in 0..<19 { time.advance(1); central.hear(token: a) }
        XCTAssertEqual(reports.all.count, 1)
        time.advance(1)
        central.hear(token: a)
        XCTAssertEqual(reports.all.count, 2)
        XCTAssertEqual(reports.all.last?.first?.ageSecs, 0)
    }

    func testANewTokenInsideTheFloorWaitsForTheFloorAndIsThenSentWithoutAnotherAdvertisement() {
        let (scanner, central, time, reports) = make()
        scanner.start(mode: .foreground)
        central.hear(token: a)
        time.advance(4)
        central.hear(token: b)
        XCTAssertEqual(reports.all.count, 1, "the PBX would answer 429")
        time.advance(6)
        XCTAssertEqual(reports.all.count, 2)
        XCTAssertEqual(Set(reports.all[1].map(\.token)), [a, b])
        let gaps = reports.all.count
        time.advance(5)
        XCTAssertEqual(reports.all.count, gaps)
    }

    func testNoTwoReportsAreCloserThan10SecondsWhateverIsHeard() {
        let (scanner, central, time, _) = make()
        var times: [TimeInterval] = []
        scanner.onReport = { _ in times.append(time.now) }
        scanner.start(mode: .foreground)
        for i in 0..<200 {
            central.hear(token: i % 3 == 0 ? a : String(format: "%024x", i))
            time.advance(0.7)
        }
        XCTAssertGreaterThan(times.count, 3)
        for (x, y) in zip(times, times.dropFirst()) { XCTAssertGreaterThanOrEqual(y - x, 10 - 1e-9) }
    }

    func testReportsNeverCarryMoreThan32() {
        let (scanner, central, _, reports) = make()
        scanner.start(mode: .foreground)
        for i in 0..<40 { central.hear(token: String(format: "%024x", i)) }
        XCTAssertEqual(reports.all.first?.count, 1, "the first advertisement reported at once")
        let (s2, c2, t2, r2) = make()
        s2.start(mode: .foreground)
        c2.hear(token: a)
        t2.advance(5)
        for i in 0..<40 { c2.hear(token: String(format: "%024x", i)) }
        t2.advance(5)
        XCTAssertEqual(r2.all.last?.count, 32)
    }

    func testAdvertisementsThatAreNotTheContractsAreIgnored() {
        let (scanner, central, _, reports) = make()
        scanner.start(mode: .foreground)
        central.onAdvertisement?(BleAdvertisement(serviceData: [BleContract.serviceUUID: Data([9, 9])], serviceUUIDs: [], rssi: -50))
        central.onAdvertisement?(BleAdvertisement(serviceData: [:], serviceUUIDs: [CBUUID(string: "180D")], rssi: -50))
        XCTAssertTrue(reports.all.isEmpty)
    }

    func testTheTokenUUIDFormIsReportedAsTheSameToken() {
        let (scanner, central, _, reports) = make()
        scanner.start(mode: .foreground)
        central.onAdvertisement?(BleAdvertisement(
            serviceData: [:],
            serviceUUIDs: [BleContract.serviceUUID, CBUUID(string: "01001122-3344-5566-7788-99aabb000000")], rssi: -48
        ))
        XCTAssertEqual(reports.all, [[BleSighting(token: "00112233445566778899aabb", ageSecs: 0, rssi: -48)]])
    }

    func testAnActiveCallInTheBackgroundRestartsTheScanEvery30Seconds() {
        let (scanner, central, time, reports) = make()
        scanner.start(mode: .call)
        XCTAssertEqual(central.scans.count, 1)
        central.hear(token: a)
        XCTAssertEqual(reports.all.count, 1)
        time.advance(30)
        XCTAssertEqual(central.scans.count, 2, "restarted")
        central.hear(token: a)
        XCTAssertEqual(reports.all.count, 2, "the restart's first results are reported")
        time.advance(30)
        XCTAssertEqual(central.scans.count, 3)
        time.advance(30)
        XCTAssertEqual(central.scans.count, 4)
    }

    func testLeavingCallModeStopsTheRestarts() {
        let (scanner, central, time, _) = make()
        scanner.start(mode: .call)
        scanner.start(mode: .foreground)
        let scans = central.scans.count
        time.advance(120)
        XCTAssertEqual(central.scans.count, scans)
        XCTAssertEqual(time.pendingTimers, 0)
    }

    func testAFailedReportIsSentAgainWithTheNextSighting() {
        let (scanner, central, time, reports) = make()
        scanner.start(mode: .background)
        let token = "00112233445566778899aabb"
        central.hear(token: token)
        XCTAssertEqual(reports.all.count, 1)
        scanner.reportFailed()
        time.advance(10)
        central.hear(token: token)
        XCTAssertEqual(reports.all.count, 2, "the new-token report was lost, so it goes again")
    }

    func testTheBackgroundScanIsOneFilteredScanThatAWakeRestarts() {
        let (scanner, central, _, reports) = make()
        scanner.start(mode: .background)
        XCTAssertEqual(central.scans, [false], "the background ignores duplicates anyway")
        central.hear(token: a)
        XCTAssertEqual(reports.all.count, 1)
        central.onWake?()
        XCTAssertEqual(central.scans.count, 2, "a wake restarts the scan")
        central.hear(token: a)
        XCTAssertEqual(reports.all.count, 1, "within the 10 s floor: nothing more yet")
    }

    func testAWakeAfterStopDoesNothing() {
        let (scanner, central, _, _) = make()
        scanner.start(mode: .background)
        scanner.stop()
        let scans = central.scans.count
        scanner.wake()
        XCTAssertEqual(central.scans.count, scans)
    }

    func testStoppingForgetsWhatWasHeardAndSilencesTheRadio() {
        let (scanner, central, time, reports) = make()
        scanner.start(mode: .foreground)
        central.hear(token: a)
        scanner.stop()
        XCTAssertFalse(central.isScanning)
        central.hear(token: b)
        time.advance(60)
        XCTAssertEqual(reports.all.count, 1, "an advertisement after stop is not reported")
        scanner.start(mode: .foreground)
        central.hear(token: a)
        XCTAssertEqual(reports.all.last?.map(\.token), [a], "memory was cleared, only a is in it")
    }
}

// MARK: - Gating in the model

@MainActor
final class BleGatingTests: XCTestCase {
    private final class Moves: CallMoveBackend {
        func activeCalls() async throws -> [UserCall] { [] }
        func devices() async throws -> [UserDevice] { [] }
        func currentDevice(sipInstance: String) async throws -> UserDevice {
            UserDevice(registrationId: "r-me", label: nil, userAgent: nil, transport: nil, online: true)
        }
        func move(callId: String, to registrationId: String) async throws -> String { "m" }
        func moveStatus(moveId: String) async throws -> MoveStatus { MoveStatus(status: .pending, detail: nil) }
        func eventStreamRequest() async throws -> URLRequest? { nil }
    }

    private final class Backend: ProximityBackend {
        var stored = CallHandoffSettings(suggestNearby: true, autoMoveOnLeave: false, ble: false)
        var reports: [(hash: String?, seen: [BleSighting])] = []
        /// What a report that carries sightings answers; throws to fail it.
        var outcome: () throws -> ProximityReportResult = { ProximityReportResult(bleIgnored: 0) }
        var settingsError: Error?
        var settingsCalls = 0
        func settings() async throws -> CallHandoffSettings {
            settingsCalls += 1
            if let settingsError { throw settingsError }
            return stored
        }
        func saveSettings(_ settings: CallHandoffSettings) async throws -> CallHandoffSettings { stored = settings; return settings }
        func reportProximity(sipInstance: String, networkHash: String?, bleSeen: [BleSighting]) async throws -> ProximityReportResult {
            reports.append((networkHash, bleSeen))
            return bleSeen.isEmpty ? ProximityReportResult(bleIgnored: 0) : try outcome()
        }
        func reportContext(sipInstance: String, event: String) async throws -> ContextResult {
            ContextResult(action: "none", callId: nil, moveId: nil)
        }
    }

    private struct Fixture {
        let proximity: Proximity
        let backend: Backend
        let central: FakeBleCentral
        let time: FakeTime
        let defaults: UserDefaults
        var created: () -> Int
    }

    private func make(signedIn: Bool = true, deviceId: String = "dev", defaults: UserDefaults? = nil, optedIn: Bool = false) -> Fixture {
        let backend = Backend()
        backend.stored.ble = optedIn
        let central = FakeBleCentral()
        let time = FakeTime()
        var created = 0
        let scanner = BleScanner(makeCentral: { created += 1; return central }, clock: { time.now }, schedule: { time.schedule($0, $1) })
        let model = CallMoveModel(backend: Moves(), pending: PendingMoveStore())
        model.hasLocalCall = { false }
        model.deviceId = { deviceId }
        model.isSignedIn = { signedIn }
        let store = defaults ?? UserDefaults(suiteName: "BleGatingTests.\(UUID().uuidString)")!
        let proximity = Proximity(backend: backend, moves: model, ble: scanner, defaults: store)
        proximity.runInBackgroundTask = { await $0() }
        return Fixture(proximity: proximity, backend: backend, central: central, time: time, defaults: store, created: { created })
    }

    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<40 where !condition() { try? await Task.sleep(nanoseconds: 25_000_000) }
    }

    func testBluetoothIsOffByDefaultAndTheRadioIsNeverCreated() async {
        let f = make()
        await f.proximity.becameActive()
        f.proximity.resignedActive()
        await f.proximity.becameActive()
        XCTAssertEqual(f.created(), 0, "no scan, and so no permission prompt, until the person turns it on")
        XCTAssertFalse(f.proximity.ble.isRunning)
    }

    func testTurningItOnStartsAForegroundScanForTheServiceUUID() async {
        let f = make()
        await f.proximity.becameActive()
        XCTAssertEqual(f.created(), 0)
        await f.proximity.update { $0.ble = true }
        XCTAssertEqual(f.created(), 1, "the radio, and the system's question, come with the switch")
        XCTAssertEqual(f.central.scans, [true])
        XCTAssertEqual(f.proximity.ble.mode, .foreground)
    }

    func testTurningItOffStopsTheScan() async {
        let f = make(optedIn: true)
        await f.proximity.becameActive()
        XCTAssertTrue(f.central.isScanning)
        await f.proximity.update { $0.ble = false }
        XCTAssertFalse(f.central.isScanning)
        XCTAssertFalse(f.proximity.ble.isRunning)
        XCTAssertFalse(f.defaults.bool(forKey: Proximity.optInKey))
    }

    func testSignedOutNeverScansEvenWhenTheServerSaysOptedIn() async {
        let f = make(signedIn: false, optedIn: true)
        await f.proximity.becameActive()
        await f.proximity.updateBle()
        f.proximity.launched()
        XCTAssertEqual(f.created(), 0)
    }

    func testNoRegisteredDeviceMeansNoScan() async {
        let f = make(deviceId: "", optedIn: true)
        await f.proximity.becameActive()
        XCTAssertEqual(f.created(), 0)
    }

    func testSignOutStopsTheScanAndForgetsTheChoice() async {
        let f = make(optedIn: true)
        await f.proximity.becameActive()
        XCTAssertTrue(f.central.isScanning)
        f.proximity.reset()
        XCTAssertFalse(f.central.isScanning)
        XCTAssertFalse(f.defaults.bool(forKey: Proximity.optInKey))
    }

    func testBackgroundingKeepsListeningWithTheBackgroundRules() async {
        let f = make(optedIn: true)
        await f.proximity.becameActive()
        f.proximity.resignedActive()
        f.proximity.enteredBackground()
        XCTAssertTrue(f.proximity.ble.isRunning)
        XCTAssertEqual(f.proximity.ble.mode, .background)
        XCTAssertEqual(f.central.scans, [true, false])
    }

    func testACallKeepsItInCallModeAndEndingItGoesBackToBackground() async {
        let f = make(optedIn: true)
        let calls = PassthroughSubject<Bool, Never>()
        f.proximity.observeCalls(calls.eraseToAnyPublisher())
        await f.proximity.becameActive()
        f.proximity.resignedActive()
        f.proximity.enteredBackground()
        calls.send(true)
        XCTAssertEqual(f.proximity.ble.mode, .call)
        calls.send(false)
        XCTAssertEqual(f.proximity.ble.mode, .background)
        await f.proximity.becameActive()
        XCTAssertEqual(f.proximity.ble.mode, .foreground)
    }

    func testALaunchWithTheChoiceStoredScansAsABackgroundAppWithoutAskingTheServer() {
        let defaults = UserDefaults(suiteName: "BleGatingTests.launch.\(UUID().uuidString)")!
        defaults.set(true, forKey: Proximity.optInKey)
        let f = make(defaults: defaults)
        f.proximity.launched()
        XCTAssertEqual(f.created(), 1)
        XCTAssertEqual(f.proximity.ble.mode, .background)
        let off = make()
        off.proximity.launched()
        XCTAssertEqual(off.created(), 0)
    }

    func testSightingsGoToTheServerWithTheNetworkHashAndAges() async {
        let f = make(optedIn: true)
        f.proximity.readNetworkHash = { "home" }
        await f.proximity.becameActive()
        let token = "00112233445566778899aabb"
        f.central.hear(token: token, rssi: -61)
        await settle { f.backend.reports.contains { !$0.seen.isEmpty } }
        let report = f.backend.reports.first { !$0.seen.isEmpty }
        XCTAssertEqual(report?.seen, [BleSighting(token: token, ageSecs: 0, rssi: -61)])
        XCTAssertEqual(report?.hash, "home", "the same request carries the network hash")
    }

    func testASightingAfterOptingOutIsNotSent() async {
        let f = make(optedIn: true)
        await f.proximity.becameActive()
        await f.proximity.update { $0.ble = false }
        f.central.hear(token: "00112233445566778899aabb")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(f.backend.reports.allSatisfy { $0.seen.isEmpty })
    }

    // MARK: Foreground and background

    func testATransientInactiveStaysInTheForeground() async {
        // The Bluetooth permission alert, Control Center, the notification
        // shade and banners resign the active state without backgrounding.
        let f = make(optedIn: true)
        await f.proximity.becameActive()
        f.proximity.resignedActive()
        XCTAssertEqual(f.proximity.ble.mode, .foreground)
        await f.proximity.becameActive()
        XCTAssertEqual(f.proximity.ble.mode, .foreground)
        XCTAssertEqual(f.central.scans, [true], "no restart for a moment of inactivity")
    }

    func testOnlyTrulyEnteringTheBackgroundChangesTheMode() async {
        let f = make(optedIn: true)
        await f.proximity.becameActive()
        f.proximity.resignedActive()
        f.proximity.enteredBackground()
        XCTAssertEqual(f.proximity.ble.mode, .background)
        f.proximity.enteredForeground()
        XCTAssertEqual(f.proximity.ble.mode, .foreground)
        XCTAssertEqual(f.central.scans, [true, false, true])
    }

    func testBackgroundWithACallIsCallMode() async {
        let f = make(optedIn: true)
        let calls = PassthroughSubject<Bool, Never>()
        f.proximity.observeCalls(calls.eraseToAnyPublisher())
        await f.proximity.becameActive()
        calls.send(true)
        f.proximity.resignedActive()
        XCTAssertEqual(f.proximity.ble.mode, .foreground)
        f.proximity.enteredBackground()
        XCTAssertEqual(f.proximity.ble.mode, .call)
    }

    // MARK: The PBX's answer

    private func httpError(_ code: Int) -> PbxApiClient.ApiError {
        .httpError(statusCode: code, message: "")
    }

    func testA403ToAReportStopsScanningAndClearsTheStoredChoice() async {
        let f = make(optedIn: true)
        await f.proximity.becameActive()
        XCTAssertTrue(f.defaults.bool(forKey: Proximity.optInKey))
        f.backend.outcome = { throw self.httpError(403) }
        f.central.hear(token: "00112233445566778899aabb")
        await settle { !f.proximity.ble.isRunning }
        XCTAssertFalse(f.proximity.ble.isRunning)
        XCTAssertFalse(f.central.isScanning)
        XCTAssertFalse(f.defaults.bool(forKey: Proximity.optInKey))
        XCTAssertEqual(f.proximity.settings?.ble, false)
    }

    func testEverySightingIgnoredAsksTheServerAndStopsWhenItIsOptedOut() async {
        let f = make(optedIn: true)
        await f.proximity.becameActive()
        f.backend.stored.ble = false
        f.backend.outcome = { ProximityReportResult(bleIgnored: 1) }
        f.central.hear(token: "00112233445566778899aabb")
        await settle { !f.proximity.ble.isRunning }
        XCTAssertFalse(f.proximity.ble.isRunning)
        XCTAssertFalse(f.defaults.bool(forKey: Proximity.optInKey))
    }

    func testIgnoredSightingsWhileStillOptedInKeepScanning() async {
        let f = make(optedIn: true)
        await f.proximity.becameActive()
        let before = f.backend.settingsCalls
        f.backend.outcome = { ProximityReportResult(bleIgnored: 1) }
        f.central.hear(token: "00112233445566778899aabb")
        await settle { f.backend.settingsCalls > before }
        XCTAssertTrue(f.proximity.ble.isRunning, "an old or own token is ignored too; only the setting decides")
        XCTAssertEqual(f.proximity.settings?.ble, true)
    }

    func testALaunchChecksTheServerAndStopsWhenThePersonTurnedItOffElsewhere() async {
        let defaults = UserDefaults(suiteName: "BleGatingTests.off.\(UUID().uuidString)")!
        defaults.set(true, forKey: Proximity.optInKey)
        let f = make(defaults: defaults)
        f.proximity.launched()
        XCTAssertTrue(f.proximity.ble.isRunning, "it starts from the stored choice at once")
        await settle { !f.proximity.ble.isRunning }
        XCTAssertFalse(f.proximity.ble.isRunning)
        XCTAssertFalse(f.central.isScanning)
        XCTAssertFalse(defaults.bool(forKey: Proximity.optInKey))
    }

    func testALaunchKeepsScanningWhenTheServerCannotBeReached() async {
        let defaults = UserDefaults(suiteName: "BleGatingTests.offline.\(UUID().uuidString)")!
        defaults.set(true, forKey: Proximity.optInKey)
        let f = make(defaults: defaults)
        f.backend.settingsError = httpError(503)
        f.proximity.launched()
        await settle { f.backend.settingsCalls > 0 }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(f.proximity.ble.isRunning)
        XCTAssertTrue(defaults.bool(forKey: Proximity.optInKey))
    }

    // MARK: Failures keep what is pending

    func testAReportThatFailsOr429sIsSentAgainAtTheNextOpportunity() async {
        for code in [429, 500] {
            let f = make(optedIn: true)
            await f.proximity.becameActive()
            let token = "00112233445566778899aabb"
            f.backend.outcome = { throw self.httpError(code) }
            f.central.hear(token: token)
            await settle { f.backend.reports.contains { !$0.seen.isEmpty } }
            try? await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertTrue(f.proximity.ble.isRunning, "\(code) does not stop the scan")
            f.backend.outcome = { ProximityReportResult(bleIgnored: 0) }
            f.time.advance(10)
            f.central.hear(token: token)
            await settle { f.backend.reports.filter { !$0.seen.isEmpty }.count == 2 }
            XCTAssertEqual(f.backend.reports.filter { !$0.seen.isEmpty }.count, 2, "\(code): the lost report is retried")
        }
    }

    // MARK: System permission

    func testADeniedBluetoothPermissionIsShownAndClearsWhenAllowed() async {
        let f = make(optedIn: true)
        await f.proximity.becameActive()
        XCTAssertFalse(f.proximity.bluetoothDenied)
        f.central.onPermission?(.denied)
        XCTAssertTrue(f.proximity.bluetoothDenied)
        f.central.onPermission?(.allowed)
        XCTAssertFalse(f.proximity.bluetoothDenied)
        f.central.onPermission?(.denied)
        await f.proximity.update { $0.ble = false }
        XCTAssertFalse(f.proximity.bluetoothDenied, "off means nothing to warn about")
    }
}
