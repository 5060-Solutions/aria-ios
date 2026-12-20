import AriaKit
import Foundation

/// Signs the provisioned extension in to the PBX and the push gateway, and
/// out again.
///
/// This used to live inside `SettingsView`, which meant the only way to bring
/// the SIP engine up was to have that screen run a login. It is shared now so
/// setup, settings and the launch-time restore all go through one path.
@MainActor
final class AccountSession: ObservableObject {
    static let shared = AccountSession()

    @Published private(set) var isConnecting = false
    @Published var errorMessage: String?
    /// True while a PBX session token is held.
    @Published private(set) var hasSession: Bool

    private init() {
        hasSession = KeychainStore.get(KeychainStore.jwtKey) != nil
    }

    #if DEBUG
    /// Fixture mode: report a session without a token in the Keychain.
    func applyFixture(signedIn: Bool) {
        hasSession = signedIn
        isConnecting = false
        errorMessage = nil
    }
    #endif

    // MARK: - Provisioning

    /// Every setup entry point, including a link opened outside Settings, goes
    /// through here. Adding a line must never replace a signed-in account.
    func connect(_ credentials: ProvisioningCredentials) async throws {
        if AccountSettings.load().isProvisioned &&
            (hasSession || UserDefaults.standard.string(forKey: AccountSettings.Key.extensionId)?.isEmpty == false) {
            try await PhoneLines.shared.add(credentials)
        } else {
            applyProvisioning(credentials)
            login()
        }
    }

    /// Persist a scanned (and confirmed) first account.
    private func applyProvisioning(_ credentials: ProvisioningCredentials) {
        let previous = AccountSettings.load()
        let previousPassword = KeychainStore.get(KeychainStore.sipPasswordKey)
        let previousJwt = KeychainStore.get(KeychainStore.jwtKey) ?? ""
        var account = AccountSettings(provisioning: credentials)
        // Keep the gateway learnt from the last login until the next one
        // replaces it: an account switch resets the engine regardless.
        account.gatewayUrl = previous.gatewayUrl
        account.save()
        // Another account's devices are never offered to this one.
        OriginateModel.shared.reset()
        // SIP password is a secret — store it in the Keychain, never UserDefaults.
        KeychainStore.set(credentials.password, forKey: KeychainStore.sipPasswordKey)
        // The watch holds the old account: sign it out with the old JWT, or
        // send it the new password. After the save, so a re-pair reads the
        // new account.
        if previous.isProvisioned {
            WatchPairingController.shared.accountReplaced(
                previous: previous, previousPassword: previousPassword, jwt: previousJwt,
                current: account, password: credentials.password)
        }
        // A watch with Aria can be set up with the new account.
        WatchPairingController.shared.accountAdded()
    }

    // MARK: - PBX Login + Device Registration

    func login() {
        let account = AccountSettings.load()
        let password = KeychainStore.get(KeychainStore.sipPasswordKey) ?? ""

        guard !account.apiUrl.isEmpty, account.isProvisioned, !password.isEmpty else {
            errorMessage = "Missing required fields. Scan a QR code to configure."
            return
        }

        // Defense in depth: never POST the extension password to a cleartext or
        // malformed host, even if configuration was set outside the QR flow.
        guard isValidProvisioningDestination(
            apiUrl: account.apiUrl,
            server: account.registrar.isEmpty ? account.domain : account.registrar
        ) else {
            errorMessage = "Refusing to connect: the configured server is insecure or invalid. The API endpoint must use HTTPS."
            return
        }

        isConnecting = true
        errorMessage = nil

        Task {
            do {
                let client = PbxApiClient(baseUrl: account.apiUrl)

                // Step 1: Extension login
                let loginResult = try await client.extensionLogin(
                    extensionNumber: account.username,
                    password: password,
                    tenantDomain: account.domain
                )
                KeychainStore.set(loginResult.jwt, forKey: KeychainStore.jwtKey)
                hasSession = true
                UserDefaults.standard.set(loginResult.extensionId, forKey: AccountSettings.Key.extensionId)
                UserDefaults.standard.set(loginResult.tenantId, forKey: AccountSettings.Key.tenantId)

                // Step 2: Device registration with the PBX
                // The PBX's copy; updatePushToken sends it again when PushKit
                // delivers one.
                let pushToken = SipEngineManager.shared.currentPushToken ?? ""
                let defaults = UserDefaults.standard
                var gatewayToken = ""
                do {
                    let deviceResult = try await client.registerDevice(
                        jwt: loginResult.jwt,
                        pushToken: pushToken,
                        platform: "ios",
                        deviceName: DeviceReport.currentModel(fallback: .iPhone),
                        appVersion: DeviceReport.appVersion()
                    )
                    defaults.set(deviceResult.deviceId, forKey: AccountSettings.Key.pbxDeviceId)
                    if !deviceResult.gatewayUrl.isEmpty {
                        defaults.set(deviceResult.gatewayUrl, forKey: AccountSettings.Key.gatewayUrl)
                    }
                    // The PBX says which transport (and port) its mobile SIP
                    // endpoint uses; it outranks what the QR code carried.
                    if isValidTransport(deviceResult.sipTransport) {
                        defaults.set(deviceResult.sipTransport, forKey: AccountSettings.Key.transport)
                        if deviceResult.sipPort > 0 {
                            defaults.set(deviceResult.sipPort, forKey: AccountSettings.Key.port)
                        }
                    }
                    gatewayToken = deviceResult.gatewayToken
                } catch PbxApiClient.ApiError.gatewayTokenUnavailable(let deviceId, _, _) {
                    // The device was stored; only its token is missing.
                    defaults.set(deviceId, forKey: AccountSettings.Key.pbxDeviceId)
                }
                if (defaults.string(forKey: AccountSettings.Key.gatewayUrl) ?? "").isEmpty {
                    defaults.set("https://push.ariaroute.com", forKey: AccountSettings.Key.gatewayUrl)
                }

                // Only a PBX-issued gateway token authenticates to the gateway;
                // the login JWT is not one. Without a token, renew it.
                if gatewayToken.isEmpty {
                    let deviceId = defaults.string(forKey: AccountSettings.Key.pbxDeviceId) ?? ""
                    gatewayToken = try await client.renewGatewayToken(jwt: loginResult.jwt, deviceId: deviceId)
                }
                // Step 3: Build the SIP engine from what was just stored and
                // register with the gateway (gateway token, not the API JWT).
                // setGatewayToken also persists the token, so the engine can
                // be rebuilt at launch and inside a VoIP push without another
                // interactive login.
                await SipEngineManager.shared.reset()
                SipEngineManager.shared.setGatewayToken(gatewayToken)
                do {
                    try await SipEngineManager.shared.ensureReadyAsync()
                } catch SipError.awaitingPushToken {
                    // Signed in; the gateway registration follows as soon as
                    // PushKit delivers the VoIP token (updatePushToken).
                }

                // Signed in: now there is something to notify about (missed
                // calls), so this is when to ask.
                PhoneLines.shared.restore()
                LocalNotifications.requestAuthorizationIfNeeded()
                isConnecting = false
            } catch {
                isConnecting = false
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Sign Out

    func signOut() {
        let jwt = KeychainStore.get(KeychainStore.jwtKey) ?? ""
        let defaults = UserDefaults.standard
        let deviceId = defaults.string(forKey: AccountSettings.Key.pbxDeviceId) ?? ""
        let apiUrl = defaults.string(forKey: AccountSettings.Key.apiUrl) ?? ""

        // The watch first, with the values read before anything is cleared.
        let account = AccountSettings.load()
        WatchPairingController.shared.signOut(jwt: jwt, account: account.watchIdentity)

        // Unregister device from PBX in background
        if !jwt.isEmpty && !deviceId.isEmpty && !apiUrl.isEmpty {
            Task {
                _ = try? await PbxApiClient(baseUrl: apiUrl)
                    .unregisterDevice(jwt: jwt, deviceId: deviceId)
            }
        }

        // Unregister from gateway
        PhoneLines.shared.signOut()
        SipEngineManager.shared.signOut()

        // Clear all stored state, secrets included.
        AccountSettings.clear()
        KeychainStore.remove(KeychainStore.jwtKey)
        KeychainStore.remove(KeychainStore.sipPasswordKey)
        KeychainStore.remove(KeychainStore.gatewayTokenKey)
        // History belongs to the account; the next one should not see it.
        CallHistoryStore.shared.clear()
        RecordingsStore.shared.clear()
        // Nothing is left to protect, and the next account starts unlocked.
        AppLockController.shared.disableWithoutCheck()
        SelfService.shared.reset()
        VoicemailService.shared.reset()
        MessagingService.shared.reset()
        CompanyDirectory.shared.reset()
        CallMoveModel.shared.reset()
        OriginateModel.shared.reset()
        HoldForMeModel.shared.reset()
        Proximity.shared.reset()
        hasSession = false
        errorMessage = nil
    }
}
