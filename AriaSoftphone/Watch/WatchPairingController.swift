import AriaKit
import Foundation

/// What the phone remembers about the watch it set up.
protocol WatchPairingStore: AnyObject {
    /// The generation of the last pair or unpair the phone published.
    var generation: Int64 { get set }
    /// The watch's PBX device, once the watch reported one.
    var deviceId: String? { get set }
    /// The "Add this watch" switch is on.
    var paired: Bool { get set }
    /// The account was sent and the watch has not answered yet.
    var pending: Bool { get set }
}

/// `WatchPairingStore` in UserDefaults. Not cleared by `AccountSettings.clear`:
/// sign-out goes through `WatchPairingController.signOut`, which needs it.
final class DefaultsWatchPairingStore: WatchPairingStore {
    enum Key {
        static let generation = "watch.generation"
        static let deviceId = "watch.deviceId"
        static let paired = "watch.paired"
        static let pending = "watch.pending"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var generation: Int64 {
        get { (defaults.object(forKey: Key.generation) as? NSNumber)?.int64Value ?? 0 }
        set { defaults.set(NSNumber(value: newValue), forKey: Key.generation) }
    }

    var deviceId: String? {
        get { defaults.string(forKey: Key.deviceId) }
        set { defaults.set(newValue, forKey: Key.deviceId) }
    }

    var paired: Bool {
        get { defaults.bool(forKey: Key.paired) }
        set { defaults.set(newValue, forKey: Key.paired) }
    }

    var pending: Bool {
        get { defaults.bool(forKey: Key.pending) }
        set { defaults.set(newValue, forKey: Key.pending) }
    }
}

enum WatchPairingStatus: Equatable {
    /// No paired Apple Watch with the Aria watch app.
    case noWatch
    case off
    /// The account was sent; the watch finishes when the Aria app next runs.
    case waitingForWatch
    case paired
    case failed(WatchPairError)
}

/// Sets the Apple Watch up from the phone: sends the account with
/// `transferUserInfo`, publishes the pairing state as the application
/// context, reads the watch's answer, and removes the watch's PBX device on
/// unpair or sign-out.
///
/// Never logs a message dictionary or payload: they hold the SIP password.
@MainActor
final class WatchPairingController: ObservableObject {
    static let shared = WatchPairingController(
        link: WCWatchLink(),
        store: DefaultsWatchPairingStore(),
        account: { WatchPairingController.storedAccount(generation: $0) },
        unregister: { deviceId in
            let apiUrl = AccountSettings.load().apiUrl
            guard !apiUrl.isEmpty else { return }
            // Errors are ignored: a 404 means the device is already gone.
            _ = try? await PbxSession.shared.authorized {
                try await PbxApiClient(baseUrl: apiUrl).unregisterDevice(jwt: $0, deviceId: deviceId)
            }
        },
        now: { Int64(Date().timeIntervalSince1970 * 1000) }
    )

    @Published private(set) var status: WatchPairingStatus = .noWatch

    private let link: WatchLink
    private let store: WatchPairingStore
    private let account: (Int64) -> WatchAccountPayload?
    private let unregister: (_ deviceId: String) async -> Void
    private let now: () -> Int64
    /// The watch's last failure, shown until the next pair or unpair.
    private var lastError: WatchPairError?
    /// An unpair is in progress: the watch's answers are stale.
    private var unpairing = false

    init(link: WatchLink, store: WatchPairingStore, account: @escaping (Int64) -> WatchAccountPayload?,
         unregister: @escaping (_ deviceId: String) async -> Void, now: @escaping () -> Int64) {
        self.link = link
        self.store = store
        self.account = account
        self.unregister = unregister
        self.now = now
        // A pending pair can't be paired; the store wins over the link at launch.
        refresh()
    }

    /// Start WatchConnectivity. Not called in fixture mode.
    func activate() {
        link.onMessage = { [weak self] message in self?.handle(message) }
        link.onStateChange = { [weak self] in self?.refresh() }
        link.activate()
        refresh()
    }

    func refresh() {
        if unpairing {
            // The store says paired until the unregister finishes; the switch stays off.
            status = link.hasWatchApp ? .off : .noWatch
        } else if store.paired {
            status = store.pending ? .waitingForWatch : .paired
        } else if !link.hasWatchApp {
            status = .noWatch
        } else if let lastError {
            status = .failed(lastError)
        } else {
            status = .off
        }
    }

    func pair() {
        guard link.hasWatchApp, !store.paired else { return }
        let generation = WatchPairingRules.nextGeneration(previous: store.generation, nowMillis: now())
        guard let payload = account(generation) else {
            AppLog.shared.log("Watch", "Not set up: no account to send")
            return
        }
        let message: [String: Any]
        do {
            message = try payload.message()
        } catch {
            AppLog.shared.log("Watch", "Could not encode the pair message")
            return
        }
        store.generation = generation
        store.deviceId = nil
        store.paired = true
        store.pending = true
        lastError = nil
        link.transfer(message)
        publish(WatchPairingState(generation: generation, paired: true))
        AppLog.shared.log("Watch", "Sent \(WatchMessageKind.pair.rawValue)")
        refresh()
    }

    func unpair() async {
        unpairing = true
        refresh()
        // The server removal must not wait for the watch.
        if let deviceId = store.deviceId {
            await unregister(deviceId)
        }
        unpairing = false
        publishUnpaired()
    }

    /// Sign-out: unregister with the captured credentials, then publish the
    /// unpaired state. Runs before the account is cleared, without
    /// `PbxSession`, which would log in again with the account being removed.
    func signOut(jwt: String, apiUrl: String) {
        guard store.paired || store.deviceId != nil else { return }
        if let deviceId = store.deviceId, !jwt.isEmpty, !apiUrl.isEmpty {
            Task {
                try? await PbxApiClient(baseUrl: apiUrl).unregisterDevice(jwt: jwt, deviceId: deviceId)
            }
        }
        publishUnpaired()
    }

    /// pair-result and signed-out from the watch.
    func handle(_ message: [String: Any]) {
        if let result = WatchPairResult.from(message: message) {
            AppLog.shared.log("Watch", "Received \(WatchMessageKind.pairResult.rawValue)")
            handle(result)
        } else if let state = WatchPairingState.fromSignedOut(message: message) {
            AppLog.shared.log("Watch", "Received \(WatchMessageKind.signedOut.rawValue)")
            handleSignedOut(state)
        }
    }

    private func handle(_ result: WatchPairResult) {
        guard !unpairing, store.paired, result.generation == store.generation else { return }
        if let error = result.error, error != .platformUnsupported {
            // The switch goes off; so does the published state.
            lastError = error
            store.deviceId = nil
            store.paired = false
            store.pending = false
            publish(WatchPairingState(generation: store.generation, paired: false))
        } else {
            // platform_unsupported: the watch is set up, only its PBX device is missing.
            store.deviceId = result.deviceId
            store.pending = false
        }
        refresh()
    }

    /// The watch signed itself out of this pairing.
    private func handleSignedOut(_ state: WatchPairingState) {
        guard !unpairing, store.paired, state.generation == store.generation else { return }
        store.deviceId = nil
        store.paired = false
        store.pending = false
        lastError = nil
        publish(WatchPairingState(generation: store.generation, paired: false))
        refresh()
    }

    /// Cancel a still-queued pair message, publish a new generation with
    /// `paired: false`, then clear the store; each step runs even if
    /// publishing fails (the watch is out of reach).
    private func publishUnpaired() {
        link.cancelPendingTransfers()
        let generation = WatchPairingRules.nextGeneration(previous: store.generation, nowMillis: now())
        store.generation = generation
        publish(WatchPairingState(generation: generation, paired: false))
        store.deviceId = nil
        store.paired = false
        store.pending = false
        lastError = nil
        refresh()
    }

    private func publish(_ state: WatchPairingState) {
        do {
            try link.updateState(try state.context())
        } catch {
            AppLog.shared.log("Watch", "Could not publish the pairing state")
        }
    }

    // MARK: - Account

    /// The stored account, or nil when not signed in.
    static func storedAccount(generation: Int64) -> WatchAccountPayload? {
        let settings = AccountSettings.load()
        guard settings.isProvisioned, !settings.apiUrl.isEmpty,
              let password = KeychainStore.get(KeychainStore.sipPasswordKey), !password.isEmpty
        else { return nil }
        return payload(for: settings, password: password, generation: generation)
    }

    static func payload(for account: AccountSettings, password: String, generation: Int64) -> WatchAccountPayload {
        WatchAccountPayload(
            generation: generation,
            apiUrl: account.apiUrl,
            tenantDomain: account.domain,
            extensionNumber: account.username,
            sipPassword: password,
            sipDomain: account.domain,
            sipRegistrar: account.registrar.isEmpty ? nil : account.registrar,
            sipTransport: account.effectiveTransport,
            sipPort: account.effectivePort,
            displayName: account.displayName,
            voicemailNumber: account.voicemailNumber.isEmpty ? nil : account.voicemailNumber
        )
    }
}
