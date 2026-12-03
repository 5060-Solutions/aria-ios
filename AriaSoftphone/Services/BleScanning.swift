import Foundation
import CoreBluetooth

// Bluetooth proximity, iOS side: scan only.
//
// The contract is docs/ble-proximity.md in aria-cloud-pbx. This phone never
// advertises (CoreBluetooth cannot carry a token from iOS); it hears the
// other devices of the same person (desktops and Android phones advertise a
// 12-byte token the PBX issued them) and reports what it heard, with how
// long ago, to `POST /me/devices/current/proximity`.
//
// The pieces here have no Bluetooth in them, so they are tested without a
// radio: the wire format (`BleContract`), the memory of what was heard
// (`BleSightingBuffer`) and when to tell the PBX (`BleReportPolicy`).
// `BleScanner` ties them to a `BleCentral`, the one place CoreBluetooth is
// touched, which tests replace with a fake.

// MARK: - Wire format

enum BleContract {
    /// Every advertisement carries this service UUID; a scan filters on it
    /// (the only kind of scan iOS allows in the background).
    static let serviceUUIDString = "a642376b-8d80-4796-94ab-c41817c6e2b7"
    static let serviceUUID = CBUUID(string: serviceUUIDString)
    /// The payload (and the first byte of a token UUID) is version 1.
    static let version: UInt8 = 1
    static let tokenLength = 12
    static let payloadLength = 13
    /// A sighting older than this is forgotten and never reported.
    static let maxAgeSecs = 120
    /// The most entries one report may carry (more is a 422).
    static let maxPerReport = 32
    /// The PBX answers 429 to a report carrying `ble_seen` more often.
    static let minReportGap: TimeInterval = 10

    /// The token in a service-data payload: version 1 and exactly 13 bytes,
    /// returned as 24 lowercase hex digits. Anything else (a future version,
    /// another length) is ignored.
    static func token(fromServiceData data: Data) -> String? {
        let bytes = [UInt8](data)
        guard bytes.count == payloadLength, bytes[0] == version else { return nil }
        return hex(bytes[1...tokenLength])
    }

    /// The token a "token UUID" carries (what a Mac advertises, since
    /// CoreBluetooth cannot send service data): version `01`, the 12 token
    /// bytes, then `00 00 00`.
    static func token(fromTokenUUID uuid: CBUUID) -> String? {
        let bytes = [UInt8](uuid.data)
        guard bytes.count == 16, bytes[0] == version, bytes[13...15].allSatisfy({ $0 == 0 }) else { return nil }
        return hex(bytes[1...tokenLength])
    }

    /// The token an advertisement carries: the service data under the fixed
    /// UUID first, and failing that a token UUID among the advertised
    /// service UUIDs (overflow ones included). Both forms give the same
    /// token string.
    static func token(serviceData: [CBUUID: Data], serviceUUIDs: [CBUUID]) -> String? {
        if let data = serviceData[serviceUUID], let token = token(fromServiceData: data) { return token }
        for uuid in serviceUUIDs {
            if let token = token(fromTokenUUID: uuid) { return token }
        }
        return nil
    }

    private static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - What was heard

/// One entry of `ble_seen`.
struct BleSighting: Equatable {
    /// The most tokens one report may carry.
    static let maxPerReport = BleContract.maxPerReport
    /// 24 lowercase hex digits.
    let token: String
    /// Whole seconds since it was heard, 0 to 120.
    let ageSecs: Int
    /// Strongest signal in dBm; nil when the system had none to give.
    let rssi: Int?
}

/// Every token heard in the last 120 seconds, in memory only: never written
/// to disk and never logged. Times come from a monotonic clock in seconds.
struct BleSightingBuffer {
    private struct Entry {
        var lastHeard: TimeInterval
        var rssi: Int?
    }

    private var entries: [String: Entry] = [:]

    var isEmpty: Bool { entries.isEmpty }
    var count: Int { entries.count }

    /// Notes an advertisement. Returns true when the token is new: never
    /// heard, or heard again after it had been forgotten. Each token is its
    /// own entry; a rotation is two unrelated tokens and is not joined.
    @discardableResult
    mutating func record(token: String, rssi: Int?, at now: TimeInterval) -> Bool {
        prune(now: now)
        // CoreBluetooth reports 127 when the signal strength is unavailable.
        let strength = rssi.flatMap { $0 == 127 ? nil : $0 }
        if var entry = entries[token] {
            entry.lastHeard = max(entry.lastHeard, now)
            if let strength { entry.rssi = max(entry.rssi ?? strength, strength) }
            entries[token] = entry
            return false
        }
        entries[token] = Entry(lastHeard: now, rssi: strength)
        return true
    }

    /// Forgets what was last heard more than 120 seconds ago.
    mutating func prune(now: TimeInterval) {
        entries = entries.filter { now - $0.value.lastHeard <= TimeInterval(BleContract.maxAgeSecs) }
    }

    /// What to send: nothing older than 120 seconds, the freshest first
    /// (strongest signal breaking a tie), at most 32.
    func report(now: TimeInterval) -> [BleSighting] {
        entries
            .compactMap { token, entry -> BleSighting? in
                // Older than 120 seconds is dropped, not rounded down into range.
                guard now - entry.lastHeard <= TimeInterval(BleContract.maxAgeSecs) else { return nil }
                let age = Int((now - entry.lastHeard).rounded(.down))
                return BleSighting(token: token, ageSecs: max(0, age), rssi: entry.rssi)
            }
            .sorted {
                if $0.ageSecs != $1.ageSecs { return $0.ageSecs < $1.ageSecs }
                if ($0.rssi ?? Int.min) != ($1.rssi ?? Int.min) { return ($0.rssi ?? Int.min) > ($1.rssi ?? Int.min) }
                return $0.token < $1.token
            }
            .prefix(BleContract.maxPerReport)
            .map { $0 }
    }

    mutating func clear() { entries = [:] }
}

// MARK: - When to report

/// How hard the app may scan right now (the contract's table, "How an app
/// behaves, by state").
enum BleMode: Equatable {
    /// The app is in the foreground: one scan with duplicates, every
    /// advertisement delivered.
    case foreground
    /// A call keeps the process alive but the app is not in front. Core
    /// Bluetooth may still coalesce, so the scan is restarted every 30 s.
    case call
    /// Background, no call: one filtered scan, best effort.
    case background
}

/// Decides when a report goes out. Never more often than once per 10 s (the
/// PBX would answer 429 and drop the report whole); when a token is first
/// heard (or heard again after being lost); then every 20 s while heard in
/// the foreground, once per fresh batch after a scan restart otherwise; and
/// at least every 60 s whatever the state.
struct BleReportPolicy {
    static let foregroundInterval: TimeInterval = 20
    static let anyStateInterval: TimeInterval = 60

    private(set) var lastReportAt: TimeInterval?
    private var hasNewToken = false
    private var awaitingFresh = false
    private var hasFreshResults = false
    /// What the report in flight carried, so a failure can put it back.
    private var inFlightNewToken = false
    private var inFlightFresh = false

    mutating func noteSighting(isNew: Bool) {
        if isNew { hasNewToken = true }
        if awaitingFresh {
            awaitingFresh = false
            hasFreshResults = true
        }
    }

    /// The scan was restarted (or the app woke): its next results are fresh.
    mutating func noteRestart() { awaitingFresh = true }

    /// Whether a report is due, for a buffer that holds something.
    func isDue(now: TimeInterval, mode: BleMode) -> Bool {
        if let last = lastReportAt, now - last < BleContract.minReportGap { return false }
        if hasNewToken { return true }
        let since = lastReportAt.map { now - $0 } ?? .infinity
        if since >= Self.anyStateInterval { return true }
        switch mode {
        case .foreground: return since >= Self.foregroundInterval
        case .call, .background: return hasFreshResults
        }
    }

    /// Seconds until the 10 s floor lets a pending report go, when one is
    /// waiting only on the floor; nil when nothing is pending.
    func delayUntilAllowed(now: TimeInterval) -> TimeInterval? {
        guard hasNewToken || hasFreshResults, let last = lastReportAt else { return nil }
        let wait = BleContract.minReportGap - (now - last)
        return wait > 0 ? wait : nil
    }

    mutating func didReport(at now: TimeInterval) {
        lastReportAt = now
        inFlightNewToken = hasNewToken
        inFlightFresh = hasFreshResults
        hasNewToken = false
        hasFreshResults = false
    }

    /// The report that was just sent failed or was refused (a 429): what it
    /// carried is pending again, so a new token is not lost. The 10 s floor
    /// still counts from that attempt.
    mutating func reportFailed() {
        hasNewToken = hasNewToken || inFlightNewToken
        hasFreshResults = hasFreshResults || inFlightFresh
        inFlightNewToken = false
        inFlightFresh = false
    }

    mutating func reset() { self = BleReportPolicy() }
}

// MARK: - The radio

/// The system's Bluetooth permission for this app, as far as the person can
/// act on it.
enum BlePermission: Equatable {
    case allowed
    /// Denied or restricted: only the iOS Settings app can change it.
    case denied
}

/// What a scan result carries, as far as the contract reads it.
struct BleAdvertisement {
    var serviceData: [CBUUID: Data]
    var serviceUUIDs: [CBUUID]
    var rssi: Int
}

/// The one place CoreBluetooth is touched. Creating it is what can make the
/// system ask for Bluetooth permission, so the scanner creates it only when
/// the person has turned the feature on.
protocol BleCentral: AnyObject {
    var onAdvertisement: ((BleAdvertisement) -> Void)? { get set }
    /// The system relaunched the app to deliver a scan result
    /// (state restoration), or the radio came on; the scan is running.
    var onWake: (() -> Void)? { get set }
    /// The system's permission for Bluetooth became known or changed.
    var onPermission: ((BlePermission) -> Void)? { get set }
    /// Scans for the contract's service UUID, nothing else.
    func startScan(allowDuplicates: Bool)
    func stopScan()
}

/// Stops a scheduled action; the scanner schedules the 30 s restart and the
/// wait that a report's 10 s floor asks for.
protocol BleCancellable {
    func cancel()
}

// MARK: - The scanner

/// Scans while the person has opted in and is signed in (the caller's gate,
/// kept in `Proximity`), remembers what it hears and hands `onReport` the
/// sightings when the policy says so.
final class BleScanner {
    /// Called with what to put in `ble_seen`, never more than 32 entries and
    /// never more often than once per 10 s.
    var onReport: (([BleSighting]) -> Void)?
    /// The system's Bluetooth permission became known or changed.
    var onPermission: ((BlePermission) -> Void)?

    static let callRestartInterval: TimeInterval = 30

    private let makeCentral: () -> BleCentral
    private let clock: () -> TimeInterval
    private let schedule: (TimeInterval, @escaping () -> Void) -> BleCancellable

    private var central: BleCentral?
    private var buffer = BleSightingBuffer()
    private var policy = BleReportPolicy()
    private var restartTimer: BleCancellable?
    private var deferred: BleCancellable?
    private(set) var isRunning = false
    private(set) var mode: BleMode = .foreground

    init(
        makeCentral: @escaping () -> BleCentral,
        clock: @escaping () -> TimeInterval = BleScanner.monotonicSeconds,
        schedule: @escaping (TimeInterval, @escaping () -> Void) -> BleCancellable = BleScanner.dispatchSchedule
    ) {
        self.makeCentral = makeCentral
        self.clock = clock
        self.schedule = schedule
    }

    /// Whether the radio has been created yet (it is not until the feature
    /// is on).
    var hasCentral: Bool { central != nil }

    /// Starts (or retunes) scanning for `mode`.
    func start(mode newMode: BleMode) {
        let wasRunning = isRunning
        let changed = newMode != mode
        mode = newMode
        isRunning = true
        if central == nil {
            let created = makeCentral()
            created.onAdvertisement = { [weak self] in self?.heard($0) }
            created.onWake = { [weak self] in self?.wake() }
            created.onPermission = { [weak self] in self?.onPermission?($0) }
            central = created
        }
        if !wasRunning || changed { restartScan() }
        updateRestartTimer()
    }

    func stop() {
        isRunning = false
        restartTimer?.cancel()
        restartTimer = nil
        deferred?.cancel()
        deferred = nil
        central?.stopScan()
        buffer.clear()
        policy.reset()
    }

    /// The report `onReport` was given did not get through (an error or a
    /// 429): what it carried is sent again with the next sighting or wake.
    func reportFailed() {
        policy.reportFailed()
    }

    /// A wake (a restoration, the radio coming on, the app opening): the
    /// scan is restarted so the system delivers what it sees again, and
    /// what that finds is reported once.
    func wake() {
        guard isRunning else { return }
        restartScan()
    }

    private func restartScan() {
        policy.noteRestart()
        central?.stopScan()
        central?.startScan(allowDuplicates: mode != .background)
    }

    private func updateRestartTimer() {
        restartTimer?.cancel()
        restartTimer = nil
        guard isRunning, mode == .call else { return }
        restartTimer = schedule(Self.callRestartInterval) { [weak self] in
            guard let self, self.isRunning, self.mode == .call else { return }
            self.restartScan()
            self.updateRestartTimer()
        }
    }

    private func heard(_ advertisement: BleAdvertisement) {
        guard isRunning,
              let token = BleContract.token(
                  serviceData: advertisement.serviceData, serviceUUIDs: advertisement.serviceUUIDs
              ) else { return }
        let now = clock()
        let isNew = buffer.record(token: token, rssi: advertisement.rssi, at: now)
        policy.noteSighting(isNew: isNew)
        considerReporting()
    }

    private func considerReporting() {
        let now = clock()
        buffer.prune(now: now)
        guard !buffer.isEmpty else { return }
        if policy.isDue(now: now, mode: mode) {
            deferred?.cancel()
            deferred = nil
            let sightings = buffer.report(now: now)
            guard !sightings.isEmpty else { return }
            policy.didReport(at: now)
            onReport?(sightings)
        } else if deferred == nil, let wait = policy.delayUntilAllowed(now: now) {
            // Heard something new inside the 10 s floor: say so as soon as
            // the floor allows, without waiting for the next advertisement.
            deferred = schedule(wait) { [weak self] in
                self?.deferred = nil
                self?.considerReporting()
            }
        }
    }

    // MARK: Defaults

    /// Seconds from a monotonic clock that keeps counting while the device
    /// sleeps, so ages stay true across a suspension.
    static func monotonicSeconds() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
    }

    static func dispatchSchedule(_ delay: TimeInterval, _ action: @escaping () -> Void) -> BleCancellable {
        let item = DispatchWorkItem(block: action)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return DispatchCancellable(item: item)
    }

    private struct DispatchCancellable: BleCancellable {
        let item: DispatchWorkItem
        func cancel() { item.cancel() }
    }
}

// MARK: - CoreBluetooth

/// The real radio. A restore identifier lets the system relaunch the app to
/// deliver a scan result after it ended the app (never after a force-quit).
final class CoreBluetoothCentral: NSObject, BleCentral, CBCentralManagerDelegate {
    static let restoreIdentifier = "com.solutions5060.aria.ios.ble-central"

    var onAdvertisement: ((BleAdvertisement) -> Void)?
    var onWake: (() -> Void)?
    var onPermission: ((BlePermission) -> Void)?

    private var manager: CBCentralManager?
    private var wantsScan = false
    private var allowDuplicates = false

    override init() {
        super.init()
        // Creating the manager is what asks for permission.
        manager = CBCentralManager(
            delegate: self, queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier]
        )
    }

    func startScan(allowDuplicates: Bool) {
        wantsScan = true
        self.allowDuplicates = allowDuplicates
        scanIfPossible()
    }

    func stopScan() {
        wantsScan = false
        manager?.stopScan()
    }

    private func scanIfPossible() {
        guard wantsScan, let manager, manager.state == .poweredOn else { return }
        manager.scanForPeripherals(
            withServices: [BleContract.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: allowDuplicates]
        )
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch CBManager.authorization {
        case .denied, .restricted: onPermission?(.denied)
        case .allowedAlways: onPermission?(.allowed)
        default: break
        }
        guard central.state == .poweredOn, wantsScan else { return }
        scanIfPossible()
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        // The scan is being handed back; the scanner restarts it for fresh
        // discoveries and reports from a background task.
        onWake?()
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let data = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
        // Overflow UUIDs are where a Mac's token UUID can end up.
        let advertised = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let overflow = advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? []
        onAdvertisement?(BleAdvertisement(serviceData: data, serviceUUIDs: advertised + overflow, rssi: RSSI.intValue))
    }
}
