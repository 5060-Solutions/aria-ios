import AriaKit
import Foundation

// While the app runs, the phone tells the PBX whether its paired Aria watch is
// connected, so the PBX can leave the watch silent while the phone is
// reachable. The watch sends nothing. Best-effort: a failed report changes
// nothing, and the watch simply keeps ringing as before.

enum WatchConnectedRules {
    /// The watch registration id to report for. The row of `GET /me/devices`
    /// that is a watch and matches the stored id; else the only watch row;
    /// else the id the watch gave in its pair result.
    static func resolveWatchId(devices: [UserDevice], storedId: String?) -> String? {
        let watches = devices.filter { $0.kind == "watch" }
        if let storedId,
           let match = watches.first(where: { $0.registrationId.caseInsensitiveCompare(storedId) == .orderedSame }) {
            return match.registrationId
        }
        if watches.count == 1 { return watches[0].registrationId }
        return storedId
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

    /// The PBX believes a report for 600 s.
    static let reportInterval: TimeInterval = 240

    private let store: WatchPairingStore
    private let session: WatchSessionStateProviding
    private let backend: WatchConnectedBackend
    private let isSignedIn: () -> Bool
    private let sipInstance: () -> String?

    /// The resolved watch id and the pairing generation it was resolved for.
    private var cached: (generation: Int64, id: String)?
    /// The last state the PBX was told, to send the final "false" once.
    private var lastReportedConnected: Bool?
    private var timer: Timer?
    private var running = false
    private var rerun = false

    var isTimerRunning: Bool { timer != nil }

    init(store: WatchPairingStore, session: WatchSessionStateProviding, backend: WatchConnectedBackend,
         isSignedIn: @escaping () -> Bool, sipInstance: @escaping () -> String?) {
        self.store = store
        self.session = session
        self.backend = backend
        self.isSignedIn = isSignedIn
        self.sipInstance = sipInstance
    }

    /// Report on every WatchConnectivity, pair and unpair change.
    func attach(to controller: WatchPairingController) {
        controller.onChange = { [weak self] in
            Task { @MainActor in await self?.report() }
        }
        controller.beforeUnpair = { [weak self] in await self?.willUnpair() }
    }

    // MARK: Lifecycle

    func becameActive() async {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.reportInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { Task { await self?.tick() } }
        }
        await report()
    }

    func resignedActive() {
        timer?.invalidate()
        timer = nil
    }

    func tick() async { await report() }

    /// Aria is about to unpair the watch: tell the PBX once that it is gone,
    /// while its device still exists.
    func willUnpair() async {
        guard isSignedIn(), let instance = sipInstance() else { return }
        guard let id = cached?.id ?? store.deviceId else { return }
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
        defer { running = false }
        repeat {
            rerun = false
            await reportOnce()
        } while rerun
    }

    private func reportOnce() async {
        guard isSignedIn(), let instance = sipInstance() else { return }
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
        guard let id = await resolveId() else { return }
        let connected = session.sessionState.isConnected
        await send(WatchConnectedReport(deviceId: id, connected: connected), instance: instance, cache: true)
    }

    private func resolveId() async -> String? {
        if let cached, cached.generation == store.generation { return cached.id }
        do {
            let devices = try await backend.devices()
            guard let id = WatchConnectedRules.resolveWatchId(devices: devices, storedId: store.deviceId) else {
                return nil
            }
            cached = (store.generation, id)
            return id
        } catch {
            // Not cached: the next report asks again.
            return store.deviceId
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
