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
    /// The watch couldn't reach the PBX; it tries again when Aria next runs on it.
    case retrying
    case failed(WatchPairError)
}

/// Sets the Apple Watch up from the phone: sends the account with
/// `transferUserInfo`, publishes the pairing state as the application
/// context, reads the watch's answer, and removes the watch's PBX device on
/// unpair or sign-out.
///
/// Never logs a message dictionary or payload: they hold the SIP password.
@MainActor
final class WatchPairingController: ObservableObject, WatchSessionStateProviding {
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
    let store: WatchPairingStore
    private let account: (Int64) -> WatchAccountPayload?
    private let unregister: (_ deviceId: String) async -> Void
    /// Unregister with captured credentials, without `PbxSession` (which
    /// would log in again with an account that is going away).
    private let unregisterWith: (_ deviceId: String, _ jwt: String, _ apiUrl: String) async -> Void
    private let now: () -> Int64
    var sessionState: WatchSessionState { link.sessionState }
    /// Called after every state refresh: a WatchConnectivity change, a pair or
    /// an unpair. The watch-connected report follows it.
    var onChange: (() -> Void)?
    /// Awaited when an unpair starts, before the watch's PBX device goes.
    var beforeUnpair: (() async -> Void)?
    /// An unpair has started and not finished: nothing may report the watch
    /// as connected until the store says unpaired.
    var isUnpairing: Bool { unpairing }
    /// The watch's last failure, shown until the next pair or unpair.
    private var lastError: WatchPairError?
    /// An unpair is in progress: the watch's answers are stale.
    private var unpairing = false

    init(link: WatchLink, store: WatchPairingStore, account: @escaping (Int64) -> WatchAccountPayload?,
         unregister: @escaping (_ deviceId: String) async -> Void,
        unregisterWith: @escaping (_ deviceId: String, _ jwt: String, _ apiUrl: String) async -> Void
            = WatchPairingController.unregister(deviceId:jwt:apiUrl:),
        now: @escaping () -> Int64) {
        self.link = link
        self.store = store
        self.account = account
        self.unregister = unregister
        self.unregisterWith = unregisterWith
        self.now = now
        // A pending pair can't be paired; the store wins over the link at launch.
        refresh()
    }

    /// Start WatchConnectivity. Not called in fixture mode.
    func activate() {
        link.onMessage = { [weak self] message in self?.handle(message) }
        link.onStateChange = { [weak self] in self?.refresh() }
        link.onWatchChanged = { [weak self] in
            Task { await self?.watchChanged() }
        }
        link.activate()
        refresh()
    }

    func refresh() {
        updateStatus()
        onChange?()
    }

    private func updateStatus() {
        if unpairing {
            // The store says paired until the unregister finishes; the switch stays off.
            status = link.hasWatchApp ? .off : .noWatch
        } else if store.paired {
            if store.pending {
                status = lastError == .network ? .retrying : .waitingForWatch
            } else {
                status = .paired
            }
        } else if !link.hasWatchApp {
            status = .noWatch
        } else if let lastError, lastError != .network {
            // A network failure never ends the pairing (it stays `.retrying`).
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
        await beforeUnpair?()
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
    ///
    /// No final watch-connected "false" is sent, unlike `unpair()`: the
    /// watch's PBX device is removed at the same time, and the PBX forgets
    /// the report with it. A report would also need the account that is going.
    func signOut(jwt: String, apiUrl: String) {
        guard store.paired || store.deviceId != nil else { return }
        if let deviceId = store.deviceId, !jwt.isEmpty, !apiUrl.isEmpty {
            let unregisterWith = unregisterWith
            Task { await unregisterWith(deviceId, jwt, apiUrl) }
        }
        publishUnpaired()
    }

    /// A new code replaced the signed-in account. Another account (server,
    /// domain or extension): the watch is signed out with the old account's
    /// JWT and API URL, captured before the new account was saved. The same
    /// account with a new password: the watch is sent the new one.
    func accountReplaced(previous: AccountSettings, previousPassword: String?, jwt: String,
                         current: AccountSettings, password: String) {
        let sameAccount = previous.apiUrl == current.apiUrl && previous.domain == current.domain
            && previous.username == current.username
        guard sameAccount else {
            signOut(jwt: jwt, apiUrl: previous.apiUrl)
            return
        }
        guard previousPassword != password, store.paired, !unpairing else { return }
        // A queued pair holds the old password.
        link.cancelPendingTransfers()
        let deviceId = store.deviceId
        store.paired = false
        pair()
        if !store.paired {
            // Not sent (no watch app right now): sign the watch out instead.
            store.paired = true
            store.deviceId = deviceId
            signOut(jwt: jwt, apiUrl: previous.apiUrl)
        }
    }

    /// The user switched to another Apple Watch: the new one holds no account.
    /// Remove the old watch's device and turn the switch off.
    func watchChanged() async {
        guard store.paired || store.deviceId != nil, !unpairing else { return }
        await unpair()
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
        if result.error == .network {
            // The watch keeps the account and tries again when Aria next runs
            // on it: the pairing stays pending, with the reason in the footer.
            lastError = .network
            store.pending = true
        } else if let error = result.error, error != .platformUnsupported {
            // The switch goes off; so does the published state. A watch that
            // was set up and is now refused can't remove its own device.
            if let deviceId = store.deviceId {
                let unregister = unregister
                Task { await unregister(deviceId) }
            }
            lastError = error
            store.deviceId = nil
            store.paired = false
            store.pending = false
            publish(WatchPairingState(generation: store.generation, paired: false))
        } else {
            // platform_unsupported: the watch is set up, only its PBX device is missing.
            store.deviceId = result.deviceId
            store.pending = false
            lastError = nil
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

    /// Errors are ignored: a 404 means the device is already gone.
    nonisolated static func unregister(deviceId: String, jwt: String, apiUrl: String) async {
        try? await PbxApiClient(baseUrl: apiUrl).unregisterDevice(jwt: jwt, deviceId: deviceId)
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
