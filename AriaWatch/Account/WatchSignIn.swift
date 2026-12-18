import AriaKit
import Foundation

enum WatchSignInResult: Equatable {
    case signedIn(deviceId: String?)
    case needsPairing
    case network
}

/// Signs the watch in with its own JWT, then registers its PBX device.
struct WatchSignIn {
    let store: WatchAccountStore
    let client: (String) -> PbxApiClient

    init(store: WatchAccountStore, client: @escaping (String) -> PbxApiClient) {
        self.store = store
        self.client = client
    }

    /// Extension login, then a best-effort `registerDevice` (platform
    /// `watchos`) when no device is known yet. A refused registration still
    /// signs in.
    ///
    /// An unpair that lands while a request is out (`heldGeneration`
    /// changes) wins: nothing from the late answer is kept.
    func signIn() async -> WatchSignInResult {
        guard let account = store.account else { return .needsPairing }
        let generation = store.heldGeneration
        let api = client(account.apiUrl)
        let jwt: String
        do {
            jwt = try await Self.login(store: store, api: api)
        } catch PbxSessionError.notSignedIn {
            return .needsPairing
        } catch {
            return Self.isRetryable(error) ? .network : .needsPairing
        }

        if let known = store.pbxDeviceId { return .signedIn(deviceId: known) }
        do {
            // The watch has no push token in this phase.
            let device = try await api.registerDevice(
                jwt: jwt, pushToken: "", platform: WatchPlatform.platform,
                deviceName: WatchPlatform.deviceName, appVersion: WatchPlatform.appVersion)
            guard store.heldGeneration == generation else {
                // Unpaired meanwhile: take the new device row away again.
                await Self.removeLate(deviceId: device.deviceId, jwt: jwt, api: api, account: account.identity,
                                      store: store)
                return .needsPairing
            }
            store.pbxDeviceId = device.deviceId
            store.deviceRegistrationRefused = false
            return .signedIn(deviceId: device.deviceId)
        } catch PbxApiClient.ApiError.gatewayTokenUnavailable(let deviceId, _, _) {
            guard store.heldGeneration == generation else {
                await Self.removeLate(deviceId: deviceId, jwt: jwt, api: api, account: account.identity,
                                      store: store)
                return .needsPairing
            }
            // The device row exists; the watch has no gateway use for the token.
            store.pbxDeviceId = deviceId
            return .signedIn(deviceId: deviceId)
        } catch PbxApiClient.ApiError.httpError(let code, _) where code == 400 {
            guard store.heldGeneration == generation else { return .needsPairing }
            store.deviceRegistrationRefused = true
            return .signedIn(deviceId: nil)
        } catch {
            guard store.heldGeneration == generation else { return .needsPairing }
            return .signedIn(deviceId: nil)
        }
    }

    /// Remove a device row registered after an unpair. 204 and 404 are done;
    /// a 400 or 422 is dropped. The PBX now always answers 204; a transport
    /// failure, an older server's 502, another failure or no answer leaves a
    /// pending entry for the next activation, which `WatchRemovalRetry` runs
    /// only while that same account is held again.
    private static func removeLate(deviceId: String, jwt: String, api: PbxApiClient, account: AccountIdentity,
                                   store: WatchAccountStore) async {
        let outcome = (try? await api.unregisterDevice(jwt: jwt, deviceId: deviceId)) ?? .retry
        if outcome == .retry {
            store.pendingRemovals.add(PendingDeviceRemoval(deviceId: deviceId, account: account))
        }
    }

    /// A login failure worth retrying later: no connection, a timeout or rate
    /// limit, or a server error. Any other refusal (a wrong tenant domain's
    /// 404, a 400) won't fix itself: set up again from the iPhone.
    static func isRetryable(_ error: Error) -> Bool {
        if error is URLError { return true }
        if case PbxApiClient.ApiError.httpError(let code, _) = error {
            return code >= 500 || code == 408 || code == 429
        }
        return false
    }

    /// Log in with the stored account and save the JWT and ids.
    ///
    /// Throws `PbxSessionError.notSignedIn` without a request when there is no
    /// account or a refusal is already recorded; a 401 or 403 records the
    /// refusal (`needsPairing`) and throws the same. Also throws it, keeping
    /// nothing, when the account was unpaired or replaced while the login was
    /// out. Other errors pass through.
    static func login(store: WatchAccountStore, api: PbxApiClient) async throws -> String {
        guard !store.needsPairing, let account = store.account else {
            throw PbxSessionError.notSignedIn
        }
        let generation = store.heldGeneration
        do {
            let response = try await api.extensionLogin(
                extensionNumber: account.extensionNumber, password: account.sipPassword,
                tenantDomain: account.tenantDomain)
            guard store.heldGeneration == generation else { throw PbxSessionError.notSignedIn }
            store.jwt = response.jwt
            store.extensionId = response.extensionId
            store.tenantId = response.tenantId
            return response.jwt
        } catch PbxApiClient.ApiError.httpError(let code, _) where code == 401 || code == 403 {
            guard store.heldGeneration == generation else { throw PbxSessionError.notSignedIn }
            store.jwt = nil
            store.needsPairing = true
            throw PbxSessionError.notSignedIn
        }
    }
}

extension WatchSignIn {
    /// `login` for a session already set up. A refusal ends this pairing: the
    /// SIP password goes, and the phone is told (`sign_in_failed`) so its
    /// switch turns off and it removes the watch's device.
    static func relogin(store: WatchAccountStore, api: PbxApiClient,
                        send: ([String: Any]) -> Void) async throws -> String {
        do {
            return try await login(store: store, api: api)
        } catch PbxSessionError.notSignedIn where store.needsPairing {
            KeychainStore.remove(KeychainStore.sipPasswordKey)
            if let generation = store.heldGeneration,
               let message = try? WatchPairResult(generation: generation, deviceId: nil, error: .signInFailed).message() {
                send(message)
            }
            throw PbxSessionError.notSignedIn
        }
    }
}

/// The watch's PBX session: the stored JWT, and one relogin on a 401. A
/// relogin the PBX refuses means "set up again from your iPhone".
func makeWatchSession(store: WatchAccountStore, client: @escaping (String) -> PbxApiClient,
                      send: @escaping ([String: Any]) -> Void = { PhoneLink.shared.send($0) }) -> PbxSession {
    PbxSession(dependencies: .init(
        storedToken: { store.needsPairing ? nil : store.jwt },
        login: {
            guard let account = store.account else { throw PbxSessionError.notSignedIn }
            return try await WatchSignIn.relogin(store: store, api: client(account.apiUrl), send: send)
        }))
}
