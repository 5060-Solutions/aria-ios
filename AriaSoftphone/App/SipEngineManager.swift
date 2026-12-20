import AriaKit
import Foundation
import Combine

/// Manages the connection to aria-mobile-core Rust library.
/// Bridges UniFFI callbacks to SwiftUI-observable state.
class SipEngineManager: ObservableObject {
    static let shared = SipEngineManager()

    @Published var isRegistered = false
    @Published var registrationError: String?
    @Published var deviceId: String?
    /// The network has a usable path (from `NetworkMonitor`).
    @Published var isNetworkAvailable = true
    /// A restore or reconnect is under way.
    @Published var isConnecting = false
    /// The core is recovering the gateway registration after a network
    /// change (`recovering`, or `auth_required` while a token is fetched).
    /// Calls continue meanwhile.
    @Published var isRecovering = false

    /// What the status chip shows: see `ConnectionState.derive`.
    var connectionState: ConnectionState {
        ConnectionState.derive(
            isProvisioned: AccountSettings.load().isProvisioned,
            isNetworkAvailable: isNetworkAvailable,
            isRegistered: isRegistered,
            isConnecting: isConnecting,
            isRecovering: isRecovering,
            error: registrationError
        )
    }

    /// Watches the network; started once at launch.
    private lazy var networkMonitor = NetworkMonitor(monitor: SystemPathMonitor()) { [weak self] change, _ in
        self?.networkChanged(change)
    }

    /// Guarded by `stateLock`: the engine is rebuilt on the setup queue and
    /// read from the main queue, call-action queues and push handling alike.
    private var _engine: AriaMobileEngine?
    /// Gateway device id from the last successful registration. Kept beside
    /// the engine because a rebuilt engine has not registered yet.
    private var _registeredDeviceId: String?
    /// The VoIP push token and the APNs alert token the gateway was last
    /// given for `_registeredDeviceId`; nil when unknown. Cleared with the
    /// device id, so a new engine, a new process or a sign-out starts from
    /// "unknown", which means "send it". A token PushKit redelivers is only
    /// skipped when it is the one recorded here: comparing with the Keychain
    /// instead let a phone registered with an empty token stay that way.
    private var _gatewayPushToken: String?
    private var _gatewayAlertToken: String?
    /// The VoIP token PushKit gave this process, for when the Keychain
    /// cannot be read (before first unlock) or the write failed.
    private var _latestPushToken: String?
    /// The gateway the current engine was built for.
    private var configuredGatewayUrl: String?
    /// The gateway token, and the one place it is held in memory. Every new
    /// engine is built with it and every renewal goes through
    /// `setGatewayToken`, so an engine can never be built with a token that
    /// a concurrent renewal has already replaced. The Keychain only persists
    /// it across launches.
    private var _gatewayToken: String?
    /// A login asked for a fresh engine while a call was up; rebuild once
    /// the call has ended.
    private var rebuildPending = false
    private let stateLock = NSLock()

    /// Serialises configure/register so a launch-time restore, a VoIP push
    /// and a login cannot build two engines at once.
    private let setupQueue = DispatchQueue(label: "com.5060.aria.engine-setup")

    private let eventHandler = SwiftEventHandler()

    /// The one audio bridge, shared by every engine instance. CallKit owns the
    /// audio session, so the call manager starts and stops this from the
    /// provider's activation callbacks.
    let audioBridge = iOSAudioBridge()

    private var engine: AriaMobileEngine? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _engine
    }

    private var registeredDeviceId: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _registeredDeviceId
    }

    private init() {}

    /// Each line has its own core and event handler, but CallKit owns just one audio session.
    func buildEngine(gatewayUrl: String, apiKey: String, handler: SwiftEventHandler) -> AriaMobileEngine {
        let config = GatewayConfig(
            baseUrl: gatewayUrl,
            apiKey: apiKey
        )
        let newEngine = AriaMobileEngine(gatewayConfig: config)
        newEngine.setDnsServers(servers: SystemDNS.servers())
        newEngine.setEventHandler(handler: handler)
        newEngine.setAudioBridge(bridge: audioBridge)
        newEngine.setCodecPreferences(codecs: CodecPreferences.load().ordered)
        return newEngine
    }

    func configure(gatewayUrl: String, apiKey: String) {
        let newEngine = buildEngine(gatewayUrl: gatewayUrl, apiKey: apiKey, handler: eventHandler)

        stateLock.lock()
        _engine = newEngine
        _registeredDeviceId = nil
        _gatewayPushToken = nil
        _gatewayAlertToken = nil
        configuredGatewayUrl = gatewayUrl
        _gatewayToken = apiKey
        rebuildPending = false
        stateLock.unlock()
    }

    /// Whether the engine has a call in any state. The engine is never
    /// rebuilt while it does: a new engine would drop the call's media.
    private func engineHasCall(_ engine: AriaMobileEngine?) -> Bool {
        engine?.getActiveCall() != nil
    }

    // An unknown or removed additional line must never send a call through the primary.
    private func engine(for key: String) -> AriaMobileEngine? {
        guard let id = PhoneLines.shared.route(key) else { return engine }
        return PhoneLines.shared.line(id)?.engine
    }

    private func renewer(for key: String?) -> GatewayTokenRenewer? {
        guard let key, let id = PhoneLines.shared.route(key) else { return .shared }
        return PhoneLines.shared.line(id)?.renewer
    }

    func ensureReady(for key: String) throws {
        guard let id = PhoneLines.shared.route(key) else { return try ensureReady() }
        guard let line = PhoneLines.shared.line(id) else { throw SipError.notConfigured }
        try line.ensureReady()
    }

    // MARK: - Session restore

    /// Bring the engine up from the stored account and register it with the
    /// gateway, unless that has already happened.
    ///
    /// The engine used to be built only by an interactive login, so after a
    /// relaunch — and in particular when PushKit cold-launches the app for an
    /// incoming call — there was no engine and the call offer could not be
    /// fetched. The engine also needs a registration before it holds a
    /// gateway auth token, so configuring alone is not enough.
    ///
    /// Blocks on the network. Never call it on the main queue.
    func ensureReady() throws {
        dispatchPrecondition(condition: .notOnQueue(.main))
        try setupQueue.sync {
            let account = AccountSettings.load()
            guard account.isProvisioned, !account.gatewayUrl.isEmpty else {
                throw SipError.notConfigured
            }
            stateLock.lock()
            var tokenRead = KeychainStore.ReadResult.notFound
            if _gatewayToken == nil {
                tokenRead = KeychainStore.read(KeychainStore.gatewayTokenKey)
                _gatewayToken = tokenRead.value
            }
            let haveToken = _gatewayToken != nil
            stateLock.unlock()

            // Before the first unlock the token is there but unreadable.
            // Renewing would need the password, equally unreadable; wait.
            if case .unavailable = tokenRead { throw SipError.keychainLocked }

            // Only a PBX-issued gateway token will do. With none stored (an
            // older install, or one cleared after a failed renewal), get one;
            // the renewal hands it to `setGatewayToken`.
            if !haveToken {
                try GatewayTokenRenewer.shared.renewBlocking()
            }

            stateLock.lock()
            let engine = _engine
            let builtFor = configuredGatewayUrl
            let registered = _engine != nil && _registeredDeviceId != nil
            let wantsRebuild = rebuildPending
            let token = _gatewayToken
            stateLock.unlock()

            guard let apiKey = token else { throw SipError.notConfigured }

            switch Self.setupStep(
                hasEngine: engine != nil,
                builtFor: builtFor,
                gatewayUrl: account.gatewayUrl,
                rebuildPending: wantsRebuild,
                hasCall: engineHasCall(engine),
                registered: registered
            ) {
            case .ready:
                return
            case .rebuild:
                configure(gatewayUrl: account.gatewayUrl, apiKey: apiKey)
            case .register:
                break
            }

            let password: String
            switch KeychainStore.read(KeychainStore.sipPasswordKey) {
            case .value(let value) where !value.isEmpty:
                password = value
            case .unavailable:
                // Locked, not missing: say so, and leave the account alone.
                throw SipError.keychainLocked
            default:
                throw SipError.missingCredentials
            }
            // An expired token is renewed and the registration retried once;
            // this is what lets a cold-start push survive a stale token.
            try withAuthRetry {
                try registerWithGateway(
                    pushToken: currentPushToken,
                    alertToken: KeychainStore.get(KeychainStore.alertTokenKey),
                    bundleId: Bundle.main.bundleIdentifier,
                    sip: account.sipCredentials(password: password)
                )
            }
        }
    }

    /// The VoIP push token to register with: the Keychain's, else the one
    /// PushKit gave this process. Nil when there is none yet.
    var currentPushToken: String? {
        stateLock.lock()
        let latest = _latestPushToken
        stateLock.unlock()
        return Self.voipPushToken(keychain: KeychainStore.get(KeychainStore.pushTokenKey), inMemory: latest)
    }

    static func voipPushToken(keychain: String?, inMemory: String?) -> String? {
        if let keychain, !keychain.isEmpty { return keychain }
        if let inMemory, !inMemory.isEmpty { return inMemory }
        return nil
    }

    /// Register with the gateway, never without a VoIP push token: an iPhone
    /// registered with an empty one is never woken for a call, and the
    /// gateway refuses such a registration. Without a token nothing is sent
    /// and `SipError.awaitingPushToken` is thrown; `updatePushToken`
    /// registers when PushKit delivers one. The alert token is optional.
    func registerWithGateway(
        pushToken: String?,
        alertToken: String?,
        bundleId: String?,
        sip: SipCredentials
    ) throws {
        guard let pushToken, !pushToken.isEmpty else {
            AppLog.shared.log("gateway", "Registration deferred: no VoIP push token yet; registering when PushKit delivers one")
            throw SipError.awaitingPushToken
        }
        try registerDevice(pushToken: pushToken, alertToken: alertToken, bundleId: bundleId, sip: sip)
    }

    enum SetupStep: Equatable {
        /// Nothing to do.
        case ready
        /// Keep the engine; register it.
        case register
        /// Build a new engine, then register it.
        case rebuild
    }

    /// What `ensureReady` must do. An engine carrying a call is never
    /// replaced, even when the account or gateway has changed: that would
    /// drop the call. The rebuild happens on the first restore after it.
    static func setupStep(
        hasEngine: Bool,
        builtFor: String?,
        gatewayUrl: String,
        rebuildPending: Bool,
        hasCall: Bool,
        registered: Bool
    ) -> SetupStep {
        let wantsNewEngine = !hasEngine || builtFor != gatewayUrl || rebuildPending
        if wantsNewEngine && !(hasEngine && hasCall) {
            return .rebuild
        }
        return registered ? .ready : .register
    }

    // MARK: - Gateway token

    /// Hand the engine a renewed gateway token. Safe mid-call: the engine
    /// does not re-register, and its background polls pick the token up.
    func setGatewayToken(_ token: String) {
        stateLock.lock()
        let engine = _engine
        _gatewayToken = token
        KeychainStore.set(token, forKey: KeychainStore.gatewayTokenKey)
        stateLock.unlock()
        engine?.setGatewayToken(token: token)
    }

    /// Run an engine call; if the gateway rejected the token, renew it and
    /// run the call once more.
    private func withAuthRetry<T>(for key: String? = nil, _ operation: () throws -> T) throws -> T {
        try Self.retryingOnAuthFailure(
            renew: {
                guard let session = self.renewer(for: key) else { throw SipError.notConfigured }
                try session.renewBlocking()
            },
            operation
        )
    }

    /// `operation`, retried once after `renew` if it failed with
    /// `AuthenticationError`. Any other error, or a second auth failure, is
    /// thrown as is.
    static func retryingOnAuthFailure<T>(renew: () throws -> Void, _ operation: () throws -> T) throws -> T {
        do {
            return try operation()
        } catch where isAuthFailure(error) {
            try renew()
            return try operation()
        }
    }

    /// The gateway answered 401: the token is missing, expired or revoked.
    static func isAuthFailure(_ error: Error) -> Bool {
        if case MobileError.AuthenticationError = error {
            return true
        }
        return false
    }

    /// `ensureReady()` off the caller's queue.
    func ensureReadyAsync() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try self.ensureReady()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Restore the session in the background, e.g. at launch. Failures are
    /// surfaced as a registration error rather than thrown.
    func restoreSessionInBackground() {
        guard AccountSettings.load().isProvisioned else { return }
        setConnecting(true)
        DispatchQueue.global(qos: .utility).async {
            do {
                try self.ensureReady()
                DispatchQueue.main.async {
                    self.isConnecting = false
                    // Still registered from before: a no-op restore leaves
                    // nothing to report, so clear a stale error.
                    if self.registeredDeviceId != nil {
                        self.isRegistered = true
                        self.registrationError = nil
                    }
                }
            } catch SipError.keychainLocked {
                // Retried when the app next becomes active, i.e. unlocked.
                AppLog.shared.log("app", "Session restore deferred: Keychain locked")
                self.setConnecting(false)
            } catch SipError.awaitingPushToken {
                // Registers when PushKit delivers the token (updatePushToken).
                self.setConnecting(false)
            } catch {
                AppLog.shared.log("session", "Restore failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.isConnecting = false
                    self.registrationError = error.localizedDescription
                }
            }
        }
    }

    private func setConnecting(_ value: Bool) {
        if Thread.isMainThread {
            isConnecting = value
        } else {
            DispatchQueue.main.async { self.isConnecting = value }
        }
    }

    // MARK: - Network

    /// Start watching the network. Called once at launch; never in fixture
    /// mode.
    func startNetworkMonitoring() {
        networkMonitor.start()
    }

    /// The last network path seen; nil before monitoring starts.
    var currentNetworkPath: NetworkPath? {
        networkMonitor.current
    }

    /// The network changed: an interface switch, a new address, or the
    /// network coming or going.
    ///
    /// The core is told about every change (`notify_network_change`), so it
    /// refreshes its gateway connection from the new path. When the network
    /// comes back the session is restored as well, in case it was lost while
    /// offline. Incoming calls do not depend on any of this: they arrive by
    /// PushKit whatever the state here.
    func networkChanged(_ change: NetworkChange) {
        AppLog.shared.log("network", "\(change)")
        let available = change != .becameUnreachable
        DispatchQueue.main.async { self.isNetworkAvailable = available }
        // Every change, the network going away included: the core moves
        // live calls' media and recovers the registration itself, and
        // reports progress through onRegistrationChanged.
        networkNotifier.signal()
        Task { @MainActor in await Proximity.shared.pathChanged() }
        if available { Task { @MainActor in WatchPairingController.shared.removals.retryAll() } }
        if available { restoreIfNeverRegistered() }
    }

    /// Re-establish after coming to the foreground, or when the user asks
    /// (the connection sheet's Reconnect): the core re-checks its gateway
    /// registration. A session that was never registered is restored.
    func reconnect() {
        networkNotifier.signal()
        restoreIfNeverRegistered()
        repairPushTokenInBackground()
    }

    /// Only an engine that has no registration at all (a launch restore that
    /// failed offline, a Keychain that was locked) needs the app to register
    /// it; an existing registration is the core's to recover.
    private func restoreIfNeverRegistered() {
        guard registeredDeviceId == nil else { return }
        restoreSessionInBackground()
    }

    /// `notify_network_change`, at once on the first path update so the
    /// media relay re-latches promptly, and once more 500 ms after the last
    /// of a burst (an interface switch reports several) so the core sees
    /// the path it settled on. The core settles bursts itself and leaves a
    /// call alone when its path is unchanged.
    private lazy var networkNotifier = Debouncer(delay: 0.5, leading: true) { [weak self] in
        PhoneLines.shared.refresh(networkChanged: true)
        guard let engine = self?.engine else { return }
        // SRV lookups go to the DNS servers of the network now in use.
        engine.setDnsServers(servers: SystemDNS.servers())
        engine.notifyNetworkChange()
    }

    /// The gateway instance holding the registration (`host:port`), for
    /// diagnostics. Changes on failover and failback.
    func currentGateway() -> String? {
        engine?.currentGateway()
    }

    // MARK: - Registration status

    /// The core's `on_registration_changed`. `deviceId` is the gateway's id
    /// for this device; it can change on failover or failback, so the latest
    /// one is kept for push-token updates and unregistering. (The PBX's
    /// device id, used for token renewal, is a different id and never
    /// changes here.)
    func registrationChanged(deviceId: String, status: String, error: String?) {
        let update = RegistrationUpdate(status: status, error: error)
        AppLog.shared.log("gateway", "Registration \(status)\(error.map { ": \($0)" } ?? "")")
        if update.replacesDeviceId, !deviceId.isEmpty {
            // A failover registers the core's retained registration, which
            // carries the tokens last given to it: the record stays valid.
            stateLock.lock()
            _registeredDeviceId = deviceId
            stateLock.unlock()
        }
        if update.needsToken {
            GatewayTokenRenewer.shared.renewInBackground()
        }
        DispatchQueue.main.async {
            var state = RegistrationUpdate.State(
                isRegistered: self.isRegistered, isRecovering: self.isRecovering,
                error: self.registrationError, deviceId: self.deviceId
            )
            update.apply(to: &state, deviceId: deviceId)
            self.isRegistered = state.isRegistered
            self.isRecovering = state.isRecovering
            self.registrationError = state.error
            self.deviceId = state.deviceId
        }
    }

    /// The gateway device id the engine currently registers under.
    var gatewayDeviceId: String? { registeredDeviceId }

    /// The VoIP push token the gateway was last given; nil when unknown.
    var gatewayPushToken: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _gatewayPushToken
    }

    /// The alert token the gateway was last given; nil when unknown.
    var gatewayAlertToken: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _gatewayAlertToken
    }

    /// Tests: run against `engine` as if it had registered as `deviceId`,
    /// the gateway holding the tokens given.
    func installEngineForTesting(
        _ engine: AriaMobileEngine?,
        registeredDeviceId deviceId: String?,
        gatewayPushToken: String? = nil,
        gatewayAlertToken: String? = nil
    ) {
        stateLock.lock()
        _engine = engine
        _registeredDeviceId = deviceId
        _gatewayPushToken = gatewayPushToken
        _gatewayAlertToken = gatewayAlertToken
        configuredGatewayUrl = engine == nil ? nil : AccountSettings.load().gatewayUrl
        stateLock.unlock()
    }

    /// Drop the engine so the next `ensureReady()` builds it from the stored
    /// account — used when a login changes it.
    ///
    /// Async: it waits its turn on the setup queue, which may be busy with a
    /// registration on the network, and must not block the caller doing so.
    /// With a call up the engine is kept and rebuilt once the call has ended.
    func reset() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            setupQueue.async {
                self.stateLock.lock()
                let engine = self._engine
                self.stateLock.unlock()

                self.stateLock.lock()
                if self.engineHasCall(engine) {
                    self.rebuildPending = true
                } else {
                    self._engine = nil
                    self._registeredDeviceId = nil
                    self._gatewayPushToken = nil
                    self._gatewayAlertToken = nil
                    self.configuredGatewayUrl = nil
                }
                // The stored token may have changed with the login.
                self._gatewayToken = nil
                self.stateLock.unlock()

                DispatchQueue.main.async {
                    self.isRegistered = false
                    self.deviceId = nil
                    self.isConnecting = false
                }
                continuation.resume()
            }
        }
    }

    // MARK: - Push token

    /// Tell the gateway about a VoIP push token from PushKit.
    ///
    /// Without this a token rotation left the gateway pushing to a dead token
    /// and incoming calls silently stopped. The token is persisted first, so
    /// an engine that is not registered yet picks it up when it registers.
    ///
    /// PushKit redelivers the same token on every launch. It is skipped only
    /// when the gateway is known to hold it already (`gatewayPushToken`), not
    /// when the Keychain does: a phone registered with an empty token, or
    /// whose launch restore raced this delivery, otherwise never got it.
    func updatePushToken(_ token: String) {
        stateLock.lock()
        _latestPushToken = token
        stateLock.unlock()
        KeychainStore.set(token, forKey: KeychainStore.pushTokenKey)
        PhoneLines.shared.refresh()
        guard AccountSettings.load().isProvisioned else { return }
        DispatchQueue.global(qos: .utility).async {
            do {
                let result = try self.syncPushToken(token, ensureRegistered: { try self.ensureReady() })
                if result == .updated {
                    AppLog.shared.log("gateway", "Sent the VoIP push token to the gateway")
                }
            } catch SipError.keychainLocked {
                AppLog.shared.log("app", "Push token update deferred: Keychain locked")
            } catch {
                AppLog.shared.log("app", "Push token update failed: \(error)")
            }
        }
        // The PBX keeps its own copy of the push token for the device.
        Task {
            await Self.updatePbxPushToken(token)
        }
    }

    /// PushKit withdrew the VoIP token: stop offering it to registrations.
    func pushTokenInvalidated() {
        KeychainStore.remove(KeychainStore.pushTokenKey)
        stateLock.lock()
        _latestPushToken = nil
        stateLock.unlock()
    }

    enum TokenSync: Equatable {
        /// The gateway already holds this token.
        case alreadyCurrent
        /// A registration made just now carried it.
        case registered
        /// The registered device was updated with it.
        case updated
        /// No registered engine to give it to; the next registration does.
        case deferred
    }

    /// Make sure the gateway holds `token`: register if not registered
    /// (`ensureRegistered`, which reads the stored token), then update the
    /// registered device unless the gateway is known to hold it already. The
    /// update also replaces the token in the core's retained registration,
    /// which failover re-registers with. Blocks on the network.
    func syncPushToken(_ token: String, ensureRegistered: () throws -> Void) throws -> TokenSync {
        let wasRegistered = registeredDeviceId != nil
        if !wasRegistered { try ensureRegistered() }
        stateLock.lock()
        let engine = _engine
        let deviceId = _registeredDeviceId
        let held = _gatewayPushToken
        stateLock.unlock()
        guard let engine, let deviceId else { return .deferred }
        if held == token { return wasRegistered ? .alreadyCurrent : .registered }
        try withAuthRetry {
            try engine.updatePushToken(deviceId: deviceId, newToken: token)
        }
        stateLock.lock()
        if _engine === engine { _gatewayPushToken = token }
        stateLock.unlock()
        return .updated
    }

    /// Installed phones may have registered with an empty token, and this
    /// process may not know what the gateway holds: when registered, send
    /// `token` unless the gateway is known to hold it. Never registers; an
    /// unregistered engine is the restore's to register. Sends at most once
    /// per token, since a success records it.
    func repairPushToken(_ token: String?) throws -> TokenSync {
        guard let token, !token.isEmpty, registeredDeviceId != nil else { return .deferred }
        return try syncPushToken(token, ensureRegistered: {})
    }

    /// `repairPushToken` off the main queue, on becoming active.
    func repairPushTokenInBackground() {
        PhoneLines.shared.refresh()
        guard AccountSettings.load().isProvisioned else { return }
        DispatchQueue.global(qos: .utility).async {
            do {
                if try self.repairPushToken(self.currentPushToken) == .updated {
                    AppLog.shared.log("gateway", "Repaired the gateway's VoIP push token")
                }
            } catch {
                AppLog.shared.log("app", "Push token repair failed: \(error)")
            }
        }
    }

    /// Tell the gateway about the APNs alert token (text-message alerts),
    /// distinct from the PushKit token. Persisted first, like the VoIP token,
    /// so an engine that registers later sends it; skipped only when the
    /// gateway is known to hold it. Optional: no registration waits for it.
    func updateAlertToken(_ token: String) {
        KeychainStore.set(token, forKey: KeychainStore.alertTokenKey)
        PhoneLines.shared.refresh()
        guard AccountSettings.load().isProvisioned else { return }
        DispatchQueue.global(qos: .utility).async {
            do {
                _ = try self.syncAlertToken(token, ensureRegistered: { try self.ensureReady() })
            } catch SipError.awaitingPushToken {
                // The registration that follows the VoIP token carries it.
            } catch {
                AppLog.shared.log("app", "Alert token update failed: \(error)")
            }
        }
    }

    /// `syncPushToken` for the alert token.
    func syncAlertToken(_ token: String, ensureRegistered: () throws -> Void) throws -> TokenSync {
        let wasRegistered = registeredDeviceId != nil
        if !wasRegistered { try ensureRegistered() }
        stateLock.lock()
        let held = _gatewayAlertToken
        let registered = _engine != nil && _registeredDeviceId != nil
        stateLock.unlock()
        guard registered else { return .deferred }
        if held == token { return wasRegistered ? .alreadyCurrent : .registered }
        return try reregisterAlertToken(token) ? .updated : .deferred
    }

    /// Re-register the live engine's device with `token`. False when there
    /// is no registered engine to do it.
    @discardableResult
    func reregisterAlertToken(_ token: String) throws -> Bool {
        stateLock.lock()
        let engine = _engine
        let deviceId = _registeredDeviceId
        stateLock.unlock()
        guard let engine, let deviceId else { return false }
        try withAuthRetry {
            try engine.updateAlertToken(deviceId: deviceId, alertToken: token)
        }
        stateLock.lock()
        if _engine === engine { _gatewayAlertToken = token }
        stateLock.unlock()
        return true
    }

    /// `PUT /api/v1/devices/{id}/push-token`. A 409 (the token is already
    /// bound to another device record) is logged, not fatal: the gateway
    /// registration above is what delivers pushes.
    private static func updatePbxPushToken(_ token: String) async {
        let defaults = UserDefaults.standard
        guard let apiUrl = defaults.string(forKey: AccountSettings.Key.apiUrl), !apiUrl.isEmpty,
              let deviceId = defaults.string(forKey: AccountSettings.Key.pbxDeviceId), !deviceId.isEmpty else {
            return
        }
        do {
            try await PbxSession.shared.authorized { jwt in
                try await PbxApiClient(baseUrl: apiUrl)
                    .updatePushToken(jwt: jwt, deviceId: deviceId, pushToken: token)
            }
        } catch PbxApiClient.ApiError.httpError(let code, let message) where code == 409 {
            AppLog.shared.log("app", "PBX kept its push token (409): \(message)")
        } catch {
            AppLog.shared.log("app", "PBX push token update failed: \(error)")
        }
    }

    /// What the gateway is told about this device. Every registration says it
    /// can place a call the PBX asks for (`originate`), push-token and
    /// alert-token refreshes included: the core resends the stored one.
    static func registration(
        platform: String = "ios",
        pushToken: String,
        alertToken: String?,
        bundleId: String?,
        sip: SipCredentials
    ) -> DeviceRegistration {
        DeviceRegistration(
            platform: platform,
            pushToken: pushToken,
            bundleId: bundleId,
            alertToken: alertToken.flatMap { $0.isEmpty ? nil : $0 },
            originate: true,
            deviceModel: DeviceReport.currentModel(fallback: .iPhone),
            appVersion: DeviceReport.appVersion(),
            sip: sip
        )
    }

    /// Register this device with the push gateway. Only through
    /// `registerWithGateway`, which never sends an empty VoIP token.
    private func registerDevice(
        platform: String = "ios",
        pushToken: String,
        alertToken: String? = nil,
        bundleId: String?,
        sip: SipCredentials
    ) throws {
        guard let engine = engine else {
            throw SipError.notConfigured
        }

        let registration = Self.registration(
            platform: platform, pushToken: pushToken, alertToken: alertToken, bundleId: bundleId, sip: sip
        )

        let response = try engine.registerDevice(registration: registration)
        AppLog.shared.log("gateway", "Registered device \(response.deviceId)")
        stateLock.lock()
        if _engine === engine {
            _registeredDeviceId = response.deviceId
            _gatewayPushToken = registration.pushToken
            _gatewayAlertToken = registration.alertToken
        }
        stateLock.unlock()
        DispatchQueue.main.async {
            self.deviceId = response.deviceId
            self.isRegistered = true
            self.registrationError = nil
        }
    }

    /// Unregister from the push gateway and drop the engine. Blocks on the
    /// network, so it runs on the setup queue rather than the caller's.
    func signOut() {
        setupQueue.async {
            self.stateLock.lock()
            let engine = self._engine
            let deviceId = self._registeredDeviceId
            self._engine = nil
            self._registeredDeviceId = nil
            self._gatewayPushToken = nil
            self._gatewayAlertToken = nil
            self.configuredGatewayUrl = nil
            self._gatewayToken = nil
            self.rebuildPending = false
            self.stateLock.unlock()

            if let engine = engine, let deviceId = deviceId {
                try? engine.unregisterDevice(deviceId: deviceId)
            }
        }
        DispatchQueue.main.async {
            self.isRegistered = false
            self.deviceId = nil
            self.registrationError = nil
            self.isConnecting = false
        }
    }

    /// Handle an incoming push notification.
    func handlePushNotification(payload: PushCallPayload) throws -> CallOffer {
        guard let engine = engine(for: payload.callToken) else {
            throw SipError.notConfigured
        }
        return try withAuthRetry(for: payload.callToken) { try engine.handlePushNotification(payload: payload) }
    }

    /// Accept an incoming call.
    func acceptCall(callToken: String, video: Bool = false, codecs: [AudioCodec] = CodecPreferences.load().ordered) throws -> CallInfo {
        guard let engine = engine(for: callToken) else {
            throw SipError.notConfigured
        }
        let info = try withAuthRetry(for: callToken) {
            if video {
                return try engine.acceptVideoCall(callToken: callToken, preferredCodecs: codecs, videoCodecs: [.h264])
            }
            return try engine.acceptIncomingCall(callToken: callToken, preferredCodecs: codecs)
        }
        guard PhoneLines.shared.bind(info.callId, to: PhoneLines.shared.route(callToken)) else {
            try? engine.hangup(callId: info.callId)
            throw SipError.notConfigured
        }
        return info
    }

    /// For a call accepted as an originate offer: the refer the gateway has
    /// reported, nil while it has not. Errors as `OriginatePoller` reads them.
    func fetchOriginateRefer(callToken: String) throws -> OriginateTarget? {
        guard let engine = engine(for: callToken) else {
            throw SipError.notConfigured
        }
        return try engine.fetchOriginateRefer(callToken: callToken).map { OriginateTarget(id: $0.id, to: $0.to) }
    }

    /// Reject an incoming call.
    func rejectCall(callToken: String) throws {
        guard let engine = engine(for: callToken) else {
            throw SipError.notConfigured
        }
        try withAuthRetry(for: callToken) { try engine.rejectIncomingCall(callToken: callToken) }
    }

    /// Make an outgoing call.
    ///
    /// `callId` comes from `newOutgoingCallId()`, chosen before dialing so the
    /// call can be hung up at any point.
    func videoSession(callId: String) -> VideoSession? {
        engine(for: callId)?.videoSession(callId: callId)
    }

    func makeCall(
        callId: String,
        uri: String,
        credentials: SipCredentials,
        video: Bool = false,
        codecs: [AudioCodec] = CodecPreferences.load().ordered
    ) throws -> CallInfo {
        guard let engine = engine(for: callId) else {
            throw SipError.notConfigured
        }
        // Not retried: by the time a 401 comes back the engine has reported
        // Ringing and Ended for the attempt, so a retry would be a new call
        // behind the user's back. Renew so the next attempt works.
        do {
            if video {
                return try engine.makeVideoCallWithId(callId: callId, uri: uri, credentials: credentials,
                                                      preferredCodecs: codecs, videoCodecs: [.h264])
            }
            return try engine.makeCallWithId(callId: callId, uri: uri, credentials: credentials, preferredCodecs: codecs)
        } catch where Self.isAuthFailure(error) {
            renewer(for: callId)?.renewInBackground()
            throw error
        }
    }

    /// "Move here": pull the PBX's call `pullCallId` from another of the
    /// user's devices as the outgoing call `callId` (from
    /// `newOutgoingCallId()`). Blocks until the PBX answers, like
    /// `makeCall`. A refusal throws `NothingToPull` (SIP 404), `PullBusy`
    /// (491) or `CallFailed`, and the core ends the call.
    func pullCall(
        callId: String,
        pullCallId: String,
        credentials: SipCredentials,
        codecs: [AudioCodec] = CodecPreferences.load().ordered
    ) throws -> CallInfo {
        guard let engine = engine(for: callId) else {
            throw SipError.notConfigured
        }
        do {
            return try engine.pullCall(callId: callId, pullCallId: pullCallId, credentials: credentials, preferredCodecs: codecs)
        } catch where Self.isAuthFailure(error) {
            renewer(for: callId)?.renewInBackground()
            throw error
        }
    }

    /// Hang up an active call.
    func hangup(callId: String) throws {
        guard let engine = engine(for: callId) else { return }
        do {
            try engine.hangup(callId: callId)
        } catch where Self.isAuthFailure(error) {
            // The call has already ended locally; renew so the core's
            // fallback hangup and later calls can reach the gateway.
            renewer(for: callId)?.renewInBackground()
            throw error
        }
    }

    /// Blind-transfer an active call. Blocks for up to about 8 s. On success
    /// the engine reports `.ended` for the call; on failure the call stays up.
    func transferCall(callId: String, target: String) throws {
        guard let engine = engine(for: callId) else {
            throw SipError.notConfigured
        }
        try withAuthRetry(for: callId) { try engine.transferCall(callId: callId, target: target) }
    }

    /// Attended transfer: join the far ends of `callId` and `consultCallId`,
    /// each a call this phone answered or placed.
    /// Blocks for up to about 45 s. On success the engine reports `.ended`
    /// with reason `.transferred` for both; on failure both stay up.
    func transferAttended(callId: String, consultCallId: String) throws {
        guard let engine = engine(for: callId), engine === self.engine(for: consultCallId) else {
            throw SipError.notConfigured
        }
        try withAuthRetry(for: callId) { try engine.transferAttended(callId: callId, consultCallId: consultCallId) }
    }

    /// Hold `activeCallId` and resume `heldCallId` in one step.
    func swapCalls(activeCallId: String, heldCallId: String) throws {
        guard let engine = engine(for: activeCallId), let held = self.engine(for: heldCallId) else {
            throw SipError.notConfigured
        }
        if engine !== held {
            try engine.setHold(callId: activeCallId, onHold: true)
            do { try held.setHold(callId: heldCallId, onHold: false) }
            catch {
                try? engine.setHold(callId: activeCallId, onHold: false)
                throw error
            }
            return
        }
        try engine.swapCalls(activeCallId: activeCallId, heldCallId: heldCallId)
    }

    /// Mix two connected calls into a local three-way conference. The core
    /// takes both off hold and reports each `Connected` with `inConference`.
    /// Throws `InvalidState` unless both are connected and neither is
    /// already conferenced.
    func conferenceMerge(callA: String, callB: String) throws {
        guard let engine = engine(for: callA), engine === self.engine(for: callB) else { throw SipError.notConfigured }
        try engine.conferenceMerge(callA: callA, callB: callB)
    }

    /// End the conference: the newer call stays connected, the older one is
    /// held.
    func conferenceSplit(callId: String) throws {
        guard let engine = engine(for: callId) else { throw SipError.notConfigured }
        try engine.conferenceSplit()
    }

    /// Record a connected call to a new WAV file at `path`.
    /// With `tone`, the core also plays the consent beep to the far end.
    func startRecording(callId: String, path: String, tone: RecordingTone? = nil) throws {
        guard let engine = engine(for: callId) else { throw SipError.notConfigured }
        if let tone {
            try engine.startRecordingWithConsentTone(callId: callId, path: path, repeatSecs: tone.repeatSecs)
        } else {
            try engine.startRecording(callId: callId, path: path)
        }
    }

    /// Stop recording; returns the WAV file's path.
    func stopRecording(callId: String) throws -> String {
        guard let engine = engine(for: callId) else { throw SipError.notConfigured }
        return try engine.stopRecording(callId: callId)
    }

    func isRecording(callId: String) -> Bool {
        engine(for: callId)?.isRecording(callId: callId) ?? false
    }

    /// Hand the user's codec order to the engine; later calls offer it.
    func applyCodecPreferences(_ preferences: CodecPreferences) {
        engine?.setCodecPreferences(codecs: preferences.ordered)
        PhoneLines.shared.engines.forEach { $0.setCodecPreferences(codecs: preferences.ordered) }
    }

    /// Mute/unmute.
    func setMute(callId: String, muted: Bool) throws {
        guard let engine = engine(for: callId) else { return }
        try engine.setMute(callId: callId, muted: muted)
    }

    /// Hold/unhold.
    func setHold(callId: String, onHold: Bool) throws {
        guard let engine = engine(for: callId) else { return }
        try engine.setHold(callId: callId, onHold: onHold)
    }

    /// Send DTMF digit.
    func sendDtmf(callId: String, digit: String) throws {
        guard let engine = engine(for: callId) else { return }
        try engine.sendDtmf(callId: callId, digit: digit)
    }

    /// Get active call info.
    func getActiveCall() -> CallInfo? {
        return engine?.getActiveCall()
    }

    /// Get media stats.
    func getMediaStats(callId: String) -> MediaStats? {
        return engine(for: callId)?.getMediaStats(callId: callId)
    }

    /// Live quality figures for the in-call stats; nil before the call has
    /// media. Cheap, safe from any thread.
    func callStats(callId: String) -> CallStats? {
        return engine(for: callId)?.callStats(callId: callId)
    }

    /// Get RX audio level.
    func getRxAudioLevel(callId: String) -> Float {
        return engine(for: callId)?.getRxAudioLevel(callId: callId) ?? 0.0
    }

    /// Get TX audio level.
    func getTxAudioLevel(callId: String) -> Float {
        return engine(for: callId)?.getTxAudioLevel(callId: callId) ?? 0.0
    }

    // MARK: - On-device AI
    //
    // Wrapped here like everything else so `engine` stays private: callers get
    // a nil-safe surface and no way to hold the engine past its lifetime.

    /// True when this build has the models compiled in. The simulator slice is
    /// built without them, so this is false there and true on device.
    func aiAvailable() -> Bool {
        return engine?.aiAvailable() ?? false
    }

    func aiInit(storageDir: String, insightKey: [UInt8]?, callId: String? = nil) throws {
        let active = callId.map { engine(for: $0) } ?? engine
        try active?.aiInit(storageDir: storageDir, insightKey: insightKey)
    }

    func aiModels() -> [AiModel] {
        return engine?.aiModels() ?? []
    }

    func aiStartDownload(modelId: String) throws {
        try engine?.aiStartDownload(modelId: modelId)
    }

    func aiDownloadProgress(modelId: String) -> AiDownloadProgress? {
        return engine?.aiDownloadProgress(modelId: modelId)
    }

    func aiCancelDownload(modelId: String) {
        engine?.aiCancelDownload(modelId: modelId)
    }

    func aiDeleteModel(modelId: String) throws {
        try engine?.aiDeleteModel(modelId: modelId)
    }

    func aiStartCapture(callId: String) throws {
        try engine(for: callId)?.aiStartCapture(callId: callId)
    }

    func aiStopCapture(callId: String) {
        engine(for: callId)?.aiStopCapture(callId: callId)
    }

    /// Runs inference, so this blocks for seconds to minutes. Never call it on
    /// the main queue.
    func aiTranscribe(callId: String) throws -> AiCallInsight? {
        return try engine(for: callId)?.aiTranscribe(callId: callId)
    }

    func aiDiscardCapture(callId: String) {
        engine(for: callId)?.aiDiscardCapture(callId: callId)
    }

    func aiInsights(limit: UInt32, offset: UInt32) -> [AiInsightSummary] {
        return engine?.aiInsights(limit: limit, offset: offset) ?? []
    }

    func aiInsight(callId: String) -> AiCallInsight? {
        return engine?.aiInsight(callId: callId)
    }

    func aiDeleteInsight(callId: String) -> Bool {
        return engine?.aiDeleteInsight(callId: callId) ?? false
    }

    func aiClearInsights() -> UInt64 {
        return engine?.aiClearInsights() ?? 0
    }

    /// Whether the call's media is encrypted, as negotiated.
    func callIsEncrypted(callId: String) -> Bool {
        return engine(for: callId)?.callIsEncrypted(callId: callId) ?? false
    }
}

// MARK: - UniFFI Event Handler Bridge

/// Receives the core's events. Callbacks arrive on arbitrary threads (the
/// core's poll threads included), so each one hops to the main queue.
///
/// Call state follows the core's event contract: every call id that has been
/// reported gets exactly one `.ended`, whether from a local hangup, a remote
/// BYE, a caller cancelling before answer, a failed `makeCall` or a transfer.
final class SwiftEventHandler: MobileEventHandler {
    /// Keep the target fixed for the lifetime of this core. A late event from a
    /// removed line must never update the primary account or a replacement line.
    struct LineCallbacks: Sendable {
        let registration: @Sendable (String, String) -> Void
        let renew: @Sendable () -> Void
    }

    private let line: LineCallbacks?

    init(line: LineCallbacks? = nil) {
        self.line = line
    }

    func onRegistrationChanged(deviceId: String, status: String, error: String?) {
        if let line {
            line.registration(deviceId, status)
        } else {
            SipEngineManager.shared.registrationChanged(deviceId: deviceId, status: status, error: error)
        }
    }

    func onIncomingCall(offer: CallOffer) {
        DispatchQueue.main.async {
            CallManager.shared.handleIncomingCall(offer: offer)
        }
    }

    func onCallStateChanged(info: CallInfo) {
        DispatchQueue.main.async {
            CallManager.shared.updateCallState(info: info)
        }
    }

    /// Background work (status polls, the caller-cancel watch) had its token
    /// rejected. Fetch a new one; the engine uses it from then on.
    func onAuthRequired() {
        if let line { line.renew() }
        else { GatewayTokenRenewer.shared.renewInBackground() }
    }

    func onMediaStats(callId: String, stats: MediaStats) {
        // Update stats UI if needed
    }

    /// A call's audio stopped arriving or came back: the call screen shows
    /// "Reconnecting…" meanwhile. The core plays the beep and the chirp; the
    /// app plays nothing.
    func onMediaRecovering(callId: String, recovering: Bool) {
        DispatchQueue.main.async {
            CallManager.shared.mediaRecovering(callId: callId, recovering: recovering)
        }
    }

    func onError(context: String, message: String) {
        AppLog.shared.log("core", "\(context): \(message)")
        // A hangup the gateway did not confirm: the call is over here, but
        // the other party may still be connected. Nothing the user can act
        // on, and not a registration problem, so it is only logged.
        guard context != "hangup", line == nil else { return }
        DispatchQueue.main.async {
            SipEngineManager.shared.registrationError = "\(context): \(message)"
        }
    }
}

// MARK: - Connection state

/// The registration state the status chip and connection sheet show.
enum ConnectionState: Equatable {
    /// No account, or no network.
    case offline
    case connecting
    case registered
    case error(String)

    /// Recovering after a network change; calls continue.
    case reconnecting

    /// Offline without an account or a network; reconnecting while the core
    /// recovers after a network change; registered while the
    /// gateway has the device (a foreground re-check does not flicker it to
    /// connecting); connecting while a restore runs; otherwise the last
    /// error, or connecting when there is none yet (a launch restore that
    /// has not reported).
    static func derive(
        isProvisioned: Bool,
        isNetworkAvailable: Bool,
        isRegistered: Bool,
        isConnecting: Bool,
        isRecovering: Bool = false,
        error: String?
    ) -> ConnectionState {
        guard isProvisioned, isNetworkAvailable else { return .offline }
        if isRecovering { return .reconnecting }
        if isRegistered { return .registered }
        if isConnecting { return .connecting }
        if let error = error, !error.isEmpty { return .error(error) }
        return .connecting
    }

    /// The label paired with the status colour.
    var label: String {
        switch self {
        case .offline: return String(localized: "Offline")
        case .connecting: return String(localized: "Connecting")
        case .reconnecting: return String(localized: "Reconnecting…")
        case .registered: return String(localized: "Registered")
        case .error: return String(localized: "Error")
        }
    }
}

// MARK: - Registration updates

/// One `on_registration_changed` from the core, and what it does to the
/// app's registration state.
struct RegistrationUpdate: Equatable {
    enum Status: Equatable {
        case registered
        case unregistered
        /// A network change is being recovered from; calls continue.
        case recovering
        /// Recovery failed; the next network change retries.
        case failed
        /// The gateway refused the token; `on_auth_required` has fired and
        /// recovery resumes once a new token is set.
        case authRequired
        case unknown(String)
    }

    struct State: Equatable {
        var isRegistered: Bool
        var isRecovering: Bool
        var error: String?
        var deviceId: String?
    }

    let status: Status
    let error: String?

    init(status: String, error: String?) {
        switch status {
        case "registered": self.status = .registered
        case "unregistered": self.status = .unregistered
        case "recovering": self.status = .recovering
        case "failed": self.status = .failed
        case "auth_required": self.status = .authRequired
        default: self.status = .unknown(status)
        }
        self.error = error
    }

    /// A `registered` names the device's current gateway id, which a
    /// failover or failback may have changed.
    var replacesDeviceId: Bool { status == .registered }

    /// Make sure a token renewal runs (the core also fired
    /// `on_auth_required`; the renewer coalesces).
    var needsToken: Bool { status == .authRequired }

    func apply(to state: inout State, deviceId: String) {
        switch status {
        case .registered:
            state.isRegistered = true
            state.isRecovering = false
            state.error = nil
            if !deviceId.isEmpty { state.deviceId = deviceId }
        case .unregistered:
            state.isRegistered = false
            state.isRecovering = false
            state.error = error
        case .recovering, .authRequired:
            state.isRecovering = true
        case .failed:
            state.isRegistered = false
            state.isRecovering = false
            state.error = (error?.isEmpty == false) ? error : String(localized: "Couldn't reach the phone system.")
        case .unknown:
            break
        }
    }
}

/// Runs `action` once, `delay` after the last `signal()`. With `leading`,
/// the first signal of a burst also runs it at once, and the trailing run
/// happens only when more signals followed within the burst.
final class Debouncer {
    private let delay: TimeInterval
    private let leading: Bool
    private let queue: DispatchQueue
    private let action: () -> Void
    private let lock = NSLock()
    private var pending: DispatchWorkItem?
    /// Signals since the burst's leading run.
    private var followers = 0
    /// Counts signals, so a trailing run that lost a race to a later
    /// signal knows it is stale.
    private var generation = 0

    init(
        delay: TimeInterval,
        leading: Bool = false,
        queue: DispatchQueue = .global(qos: .utility),
        action: @escaping () -> Void
    ) {
        self.delay = delay
        self.leading = leading
        self.queue = queue
        self.action = action
    }

    func signal() {
        lock.lock()
        let startsBurst = pending == nil
        if !startsBurst { followers += 1 }
        pending?.cancel()
        generation += 1
        let mine = generation
        let item = DispatchWorkItem { [self] in endBurst(generation: mine) }
        pending = item
        lock.unlock()
        if leading, startsBurst { queue.async(execute: action) }
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// The trailing run of the burst whose last signal was `generation`;
    /// one overtaken by a later signal does nothing.
    private func endBurst(generation mine: Int) {
        lock.lock()
        guard mine == generation else {
            lock.unlock()
            return
        }
        let runs = !leading || followers > 0
        pending = nil
        followers = 0
        lock.unlock()
        if runs { action() }
    }
}

// MARK: - Error Types

enum SipError: LocalizedError {
    case notConfigured
    case missingCredentials
    case keychainLocked
    /// PushKit has not delivered a VoIP token yet; the gateway registration
    /// waits for it (`updatePushToken`).
    case awaitingPushToken

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "SIP engine not configured. Set up gateway connection first."
        case .keychainLocked:
            return "Unlock your device to connect."
        case .awaitingPushToken:
            return "Waiting for iOS to enable incoming calls. Aria connects as soon as it does."
        case .missingCredentials:
            return "The SIP password is not available. Scan your provisioning QR code again."
        }
    }
}
