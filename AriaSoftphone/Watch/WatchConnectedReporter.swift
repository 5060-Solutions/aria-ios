import AriaKit
import Foundation

// While the app runs, the phone tells the PBX whether its paired Aria watch is
// connected, so the PBX can leave the watch silent while the phone is
// reachable. The watch sends nothing. Best-effort: a failed report changes
// nothing, and the watch simply keeps ringing as before.

enum WatchConnectedRules {
    /// The watch registration id to report for: a row of `GET /me/devices`
    /// whose `kind` is "watch". Several watch rows: the one matching the
    /// stored id; else the only watch row; else nil. The id the watch gave in
    /// its pair result is never used: it comes from the device-registration
    /// table, not the registration list the PBX looks the report up in. A PBX
    /// that lists no `kind` therefore gets no report at all.
    static func resolveWatchId(devices: [UserDevice], storedId: String?) -> String? {
        let watches = devices.filter { $0.kind == "watch" }
        if let storedId,
           let match = watches.first(where: { $0.registrationId.caseInsensitiveCompare(storedId) == .orderedSame }) {
            return match.registrationId
        }
        if watches.count == 1 { return watches[0].registrationId }
        return nil
    }
}

protocol WatchConnectedBackend {
    func devices() async throws -> [UserDevice]
    func report(sipInstance: String, report: WatchConnectedReport) async throws
}

struct LiveWatchConnectedBackend: WatchConnectedBackend {
    private func withClient<T>(_ operation: @escaping (PbxApiClient, String) async throws -> T) async throws -> T {
        let apiUrl = AccountSettings.load().apiUrl
        guard !apiUrl.isEmpty else { throw PbxSessionError.notSignedIn }
        let client = PbxApiClient(baseUrl: apiUrl)
        return try await PbxSession.shared.authorized { try await operation(client, $0) }
    }

    func devices() async throws -> [UserDevice] {
        try await withClient { try await $0.userDevices(jwt: $1) }
    }

    func report(sipInstance: String, report: WatchConnectedReport) async throws {
        _ = try await withClient {
            try await $0.reportWatchConnected(jwt: $1, sipInstance: sipInstance, report: report)
        }
    }
}

@MainActor
final class WatchConnectedReporter {
    static let shared = WatchConnectedReporter(
        store: WatchPairingController.shared.store,
        session: WatchPairingController.shared,
        backend: LiveWatchConnectedBackend(),
        isSignedIn: { AccountSettings.load().isProvisioned },
        sipInstance: { CallMoveModel.shared.ownSipInstance() }
    )

    /// The PBX believes a "connected" report for 120 s, so a report every 30 s
    /// keeps a live link believed through a missed or slow report. A "not
    /// connected" report is never needed on a timer: the PBX's 120 s expiry
    /// already covers it.
    ///
    /// The timer runs only while Aria is active. There is no background mode,
    /// background task, silent audio or keep-alive: when iOS suspends the app
    /// the reports stop and the PBX lets the claim expire, which is the safe
    /// default because the watch then rings.
    static let reportInterval: TimeInterval = 30
    /// The PBX never believes an observation older than this, and `age_secs`
    /// is clamped to it. An older observation is read again first.
    static let maxObservationAge: TimeInterval = 120

    private let store: WatchPairingStore
    private let session: WatchSessionStateProviding
    private let backend: WatchConnectedBackend
    private let isSignedIn: () -> Bool
    private let sipInstance: () -> String?
    private let now: () -> Date

    /// The state the phone last observed and when: every WatchConnectivity
    /// callback, pair or unpair change refreshes it.
    private var observation: (state: WatchSessionState, at: Date)?

    /// The resolved watch id, with the pairing generation and the stored
    /// watch id it was resolved for.
    private var cached: (generation: Int64, storedId: String?, id: String)?
    /// The last state the PBX was told, to send the final "false" once.
    private var lastReportedConnected: Bool?
    private var timer: Timer?
    /// Aria is in the foreground: the timer runs while this holds and the
    /// account is signed in.
    private var active = false
    private var running = false
    private var rerun = false
    /// Unpairs waiting for the report in flight to finish.
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// The controller's unpair is under way: nothing reports "connected".
    private var isUnpairing: () -> Bool = { false }

    var isTimerRunning: Bool { timer != nil }

    init(store: WatchPairingStore, session: WatchSessionStateProviding, backend: WatchConnectedBackend,
         isSignedIn: @escaping () -> Bool, sipInstance: @escaping () -> String?,
         now: @escaping () -> Date = Date.init) {
        self.store = store
        self.session = session
        self.backend = backend
        self.isSignedIn = isSignedIn
        self.sipInstance = sipInstance
        self.now = now
    }

    /// Read the WatchConnectivity state now: a live read, so its age is 0.
    @discardableResult
    func observe() -> WatchSessionState {
        let state = session.sessionState
        observation = (state, now())
        return state
    }

    /// The last observation, read again first when it is older than the PBX
    /// believes a report.
    private func currentObservation() -> (state: WatchSessionState, age: Int) {
        if let observation, now().timeIntervalSince(observation.at) <= Self.maxObservationAge {
            let age = Int(max(0, now().timeIntervalSince(observation.at)))
            return (observation.state, min(age, Int(Self.maxObservationAge)))
        }
        return (observe(), 0)
    }

    /// Report on every WatchConnectivity, pair and unpair change.
    func attach(to controller: WatchPairingController) {
        controller.onChange = { [weak self] in
            Task { @MainActor in
                self?.observe()
                await self?.report()
            }
        }
        controller.beforeUnpair = { [weak self] in await self?.willUnpair() }
        isUnpairing = { [weak controller] in controller?.isUnpairing ?? false }
    }

    // MARK: Lifecycle

    func becameActive() async {
        active = true
        startTimer()
        observe()
        await report()
    }

    func resignedActive() {
        active = false
        stopTimer()
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.reportInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.tick() } }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    /// A timer tick reports only a connected watch. A watch that is not
    /// connected sends nothing (the PBX's expiry covers it), except the one
    /// "false" for a change the tick itself discovered after refreshing a
    /// stale observation.
    func tick() async {
        let state = currentObservation().state
        if !state.isConnected, lastReportedConnected != true { return }
        await report()
    }

    /// Aria is about to unpair the watch: tell the PBX once that it is gone,
    /// while its device still exists. A report already in flight finishes
    /// first, so the "false" is the last thing the PBX hears; reports asked
    /// for meanwhile send nothing (`isUnpairing`).
    func willUnpair() async {
        if running {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
        guard isSignedIn(), let instance = sipInstance() else { return }
        guard let id = cached?.id else { return }
        cached = nil
        lastReportedConnected = nil
        await send(WatchConnectedReport(deviceId: id, connected: false), instance: instance, cache: false)
    }

    // MARK: Reporting

    /// Report the watch's state now. Overlapping calls fold into one more run.
    func report() async {
        if running {
            rerun = true
            return
        }
        running = true
        defer {
            running = false
            let waiters = idleWaiters
            idleWaiters = []
            waiters.forEach { $0.resume() }
        }
        repeat {
            rerun = false
            await reportOnce()
        } while rerun
    }

    private func reportOnce() async {
        guard isSignedIn() else {
            // Signed out: nothing to report until the next sign-in.
            stopTimer()
            return
        }
        if active, timer == nil { startTimer() }
        guard let instance = sipInstance() else { return }
        // The unpair sends the final "false" itself.
        if isUnpairing() { return }
        guard store.paired else {
            // The watch left (it signed itself out): one last "false".
            if let id = cached?.id, lastReportedConnected == true {
                cached = nil
                lastReportedConnected = nil
                await send(WatchConnectedReport(deviceId: id, connected: false), instance: instance, cache: false)
            } else {
                cached = nil
                lastReportedConnected = nil
            }
            return
        }
        guard let id = await resolveId(), !isUnpairing(), store.paired else { return }
        let observed = currentObservation()
        await send(
            WatchConnectedReport(deviceId: id, connected: observed.state.isConnected, ageSecs: observed.age),
            instance: instance, cache: true)
    }

    private func resolveId() async -> String? {
        let storedId = store.deviceId
        if let cached, cached.generation == store.generation, cached.storedId == storedId { return cached.id }
        do {
            let devices = try await backend.devices()
            guard let id = WatchConnectedRules.resolveWatchId(devices: devices, storedId: storedId) else {
                return nil
            }
            cached = (store.generation, storedId, id)
            return id
        } catch {
            // Nothing is sent, and nothing is cached: the next report asks again.
            return nil
        }
    }

    private func send(_ report: WatchConnectedReport, instance: String, cache: Bool) async {
        do {
            try await backend.report(sipInstance: instance, report: report)
            if cache { lastReportedConnected = report.connected }
        } catch WatchConnectedError.rejected(let status) {
            AppLog.shared.log("Watch", "Watch-connected report refused (\(status))")
            cached = nil
        } catch PbxApiClient.ApiError.httpError(let status, _) {
            AppLog.shared.log("Watch", "Watch-connected report failed (\(status))")
        } catch {
            // Offline or signed out: best-effort.
        }
    }
}
