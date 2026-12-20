import AriaKit
import Foundation

/// Independent PBX and gateway sessions for one additional account. Only the audio
/// bridge (owned by CallKit) is shared. No work on the setup queue blocks another line.
final class AdditionalCallingLine: @unchecked Sendable {
    private let lock = NSLock()
    private let setup = DispatchQueue(label: "com.5060.aria.line-setup")
    private var record: SavedCallingLine
    private var current: AriaMobileEngine?
    private var connection = CallingAccount.Status.connecting
    private var retired = false
    private var retry: DispatchWorkItem?
    private var attempts = 0
    private var registeredPush: String?
    private var syncing = false
    private let session: PbxSession
    // First accessed on the serial setup queue when constructing this line's engine.
    private lazy var events = SwiftEventHandler(line: .init(
        registration: { [weak self] id, status in self?.registrationChanged(deviceID: id, status: status) },
        renew: { [weak self] in self?.renew() }
    ))
    private(set) var renewer: GatewayTokenRenewer!

    init(record: SavedCallingLine, jwt: String? = nil) {
        self.record = record
        let login = LineLogin(record: record, jwt: jwt)
        session = PbxSession(dependencies: .init(
            storedToken: { login.token },
            login: { try await login.signIn() }
        ))
        renewer = GatewayTokenRenewer(dependencies: .init(
            fetchToken: { [weak self] in
                guard let self, !self.removed else { throw SipError.notConfigured }
                return try await self.fetchToken()
            },
            apply: { [weak self] token in
                self?.change { $0.gatewayToken = token }
                self?.engine?.setGatewayToken(token: token)
            }
        ))
    }

    var saved: SavedCallingLine { lock.withLock { record } }
    var engine: AriaMobileEngine? { lock.withLock { retired ? nil : current } }
    var display: CallingAccount { lock.withLock { record.display(connection) } }
    private var removed: Bool { lock.withLock { retired } }

    private func change(_ update: (inout SavedCallingLine) -> Void) {
        lock.withLock { update(&record) }
        PhoneLines.shared.changed(self, persist: true)
    }

    private func setStatus(_ value: CallingAccount.Status) {
        let changed = lock.withLock {
            guard connection != value, !retired else { return false }
            connection = value
            return true
        }
        if changed { PhoneLines.shared.changed(self) }
    }

    /// An extra line must never register using the legacy token-takeover operation.
    func enroll(push: String) async throws -> String {
        guard !removed, !push.isEmpty else { throw SipError.awaitingPushToken }
        let client = PbxApiClient(baseUrl: saved.account.apiUrl)
        let result: PbxApiClient.DeviceResponse?
        let deviceID: String
        do {
            let response = try await session.authorized { jwt in
                try await client.registerDevice(
                    jwt: jwt, pushToken: push, platform: "ios",
                    deviceName: DeviceReport.currentModel(fallback: .iPhone),
                    appVersion: DeviceReport.appVersion(), additionalLine: true
                )
            }
            result = response
            deviceID = response.deviceId
        } catch PbxApiClient.ApiError.gatewayTokenUnavailable(let id, _, _) {
            result = nil
            deviceID = id
        }
        guard !deviceID.isEmpty else { throw SipError.notConfigured }
        change {
            $0.deviceID = deviceID
            $0.pushToken = push
            if let result, !result.gatewayUrl.isEmpty {
                $0.account.gatewayUrl = result.gatewayUrl
            } else if $0.account.gatewayUrl.isEmpty {
                $0.account.gatewayUrl = "https://push.ariaroute.com"
            }
            if let result, isValidTransport(result.sipTransport) {
                $0.account.transport = result.sipTransport
                $0.account.port = result.sipPort
            }
        }
        if let token = result?.gatewayToken, !token.isEmpty { return token }
        return try await session.authorized { jwt in
            try await client.renewGatewayToken(jwt: jwt, deviceId: deviceID)
        }
    }

    func provision(push: String) async throws {
        let token = try await enroll(push: push)
        change { $0.gatewayToken = token }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try self.ensureReady() })
            }
        }
    }

    /// Fetch capabilities with this account's session, including on a cold wake.
    func profile() async throws -> Data {
        guard !removed else { throw SipError.notConfigured }
        let client = PbxApiClient(baseUrl: saved.account.apiUrl)
        return try await session.authorized { jwt in
            guard !self.removed else { throw SipError.notConfigured }
            return try await client.send("GET", path: "/api/v1/me", token: jwt)
        }
    }

    private func fetchToken() async throws -> String {
        let line = saved
        let client = PbxApiClient(baseUrl: line.account.apiUrl)
        do {
            return try await session.authorized { jwt in
                try await client.renewGatewayToken(jwt: jwt, deviceId: line.deviceID)
            }
        } catch PbxApiClient.ApiError.httpError(404, _) {
            guard let push = SipEngineManager.shared.currentPushToken else { throw SipError.awaitingPushToken }
            return try await enroll(push: push)
        }
    }

    /// Repair the PBX independently. On a cold wake the gateway can already fetch
    /// the offer, even while a PBX login for a rotated push token is outstanding.
    private func syncPBXPush(_ push: String) {
        let line = saved
        guard line.pushToken != push, !syncing else { return }
        syncing = true
        Task {
            defer {
                setup.async {
                    self.syncing = false
                    if self.saved.pushToken != SipEngineManager.shared.currentPushToken {
                        self.scheduleRetry()
                    }
                }
            }
            guard !removed else { return }
            do {
                let client = PbxApiClient(baseUrl: line.account.apiUrl)
                try await session.authorized { jwt in
                    try await client.updatePushToken(jwt: jwt, deviceId: line.deviceID, pushToken: push)
                }
                change { $0.pushToken = push }
            } catch PbxApiClient.ApiError.httpError(404, _) {
                // A missing device is recreated with a scoped registration in fetchToken.
                _ = try? await renewer.renew()
            } catch { /* retried on this line's queue */ }
        }
    }

    func ensureReady() throws {
        dispatchPrecondition(condition: .notOnQueue(.main))
        try setup.sync { try connect() }
    }

    static func registration(for line: SavedCallingLine, push: String) -> DeviceRegistration {
        // iOS displays banners before the app can inspect the recipient.
        // Register only PushKit here. The inbox belongs to the primary line.
        SipEngineManager.registration(
            pushToken: push, alertToken: nil, bundleId: Bundle.main.bundleIdentifier,
            sip: line.account.sipCredentials(password: line.password)
        )
    }

    private func connect() throws {
        guard !removed else { throw SipError.notConfigured }
        guard let push = SipEngineManager.shared.currentPushToken else { throw SipError.awaitingPushToken }
        syncPBXPush(push)
        if engine != nil, display.status == .connected, registeredPush == push { return }
        setStatus(.connecting)
        let line = saved
        let url = line.account.gatewayUrl
        guard isTrustedGatewayURL(url, configured: url), !line.gatewayToken.isEmpty else {
            throw SipError.notConfigured
        }
        let active: AriaMobileEngine
        if let existing = engine {
            active = existing
        } else {
            active = SipEngineManager.shared.buildEngine(gatewayUrl: url, apiKey: line.gatewayToken, handler: events)
            lock.withLock { current = active }
        }
        let registration = Self.registration(for: line, push: push)
        do {
            let result = try SipEngineManager.retryingOnAuthFailure(
                renew: { try self.renewer.renewBlocking() },
                { try active.registerDevice(registration: registration) }
            )
            registeredPush = push
            if saved.gatewayDeviceID != result.deviceId { change { $0.gatewayDeviceID = result.deviceId } }
            setStatus(.connected)
            retry?.cancel()
            retry = nil
            attempts = 0
        } catch {
            setStatus(.offline)
            scheduleRetry()
            throw error
        }
    }

    func refresh(networkChanged: Bool = false) {
        setup.async {
            guard !self.removed else { return }
            if networkChanged, let active = self.engine {
                active.setDnsServers(servers: SystemDNS.servers())
                active.notifyNetworkChange()
            }
            do { try self.connect() }
            catch {
                self.setStatus(.offline)
                self.scheduleRetry()
            }
        }
    }

    private func scheduleRetry() {
        guard !removed, retry == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.retry = nil
            self?.refresh()
        }
        retry = work
        let delay = min(120, 2 << min(attempts, 6))
        attempts += 1
        setup.asyncAfter(deadline: .now() + .seconds(delay), execute: work)
    }

    private func registrationChanged(deviceID: String, status: String) {
        guard !removed else { return }
        switch RegistrationUpdate(status: status, error: nil).status {
        case .registered:
            if !deviceID.isEmpty, saved.gatewayDeviceID != deviceID { change { $0.gatewayDeviceID = deviceID } }
            setStatus(.connected)
        case .authRequired, .recovering: setStatus(.connecting)
        case .unregistered, .failed:
            setStatus(.offline)
            setup.async { self.scheduleRetry() }
        case .unknown: break
        }
    }

    private func renew() {
        Task {
            guard !removed else { return }
            do { try await renewer.renew() }
            catch {
                setStatus(.offline)
                setup.async { self.scheduleRetry() }
            }
        }
    }

    /// Stop admitting work immediately, drain any registration already in progress
    /// and retire just this device. Re-adding the same account waits for this task.
    func retire() -> Task<Void, Never> {
        lock.withLock { retired = true }
        return Task {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                setup.async {
                    self.retry?.cancel()
                    let active = self.lock.withLock { self.current }
                    let id = self.saved.gatewayDeviceID
                    if !id.isEmpty { try? active?.unregisterDevice(deviceId: id) }
                    self.lock.withLock { self.current = nil }
                    continuation.resume()
                }
            }
            let line = saved
            guard !line.deviceID.isEmpty else { return }
            let client = PbxApiClient(baseUrl: line.account.apiUrl)
            _ = try? await session.authorized { jwt in
                try await client.unregisterDevice(jwt: jwt, deviceId: line.deviceID)
            }
        }
    }
}

/// A fresh PBX session can only be used for the identity that was originally enrolled.
private final class LineLogin {
    private let record: SavedCallingLine
    private let lock = NSLock()
    private var jwt: String?
    var token: String? { lock.withLock { jwt } }

    init(record: SavedCallingLine, jwt: String?) {
        self.record = record
        self.jwt = jwt
    }

    func signIn() async throws -> String {
        let account = record.account
        let login = try await PbxApiClient(baseUrl: account.apiUrl).extensionLogin(
            extensionNumber: account.username, password: record.password, tenantDomain: account.domain
        )
        guard CallingAccount.canonicalID(login.extensionId) == record.id,
              record.tenantID == login.tenantId else { throw SipError.notConfigured }
        lock.withLock { jwt = login.jwt }
        return login.jwt
    }
}
