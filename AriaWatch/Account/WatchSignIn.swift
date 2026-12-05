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
    func signIn() async -> WatchSignInResult {
        guard let account = store.account else { return .needsPairing }
        let api = client(account.apiUrl)
        let jwt: String
        do {
            jwt = try await Self.login(store: store, api: api)
        } catch PbxSessionError.notSignedIn {
            return .needsPairing
        } catch {
            return .network
        }

        if let known = store.pbxDeviceId { return .signedIn(deviceId: known) }
        do {
            // The watch has no push token in this phase.
            let device = try await api.registerDevice(
                jwt: jwt, pushToken: "", platform: WatchPlatform.platform,
                deviceName: WatchPlatform.deviceName)
            store.pbxDeviceId = device.deviceId
            store.deviceRegistrationRefused = false
            return .signedIn(deviceId: device.deviceId)
        } catch PbxApiClient.ApiError.gatewayTokenUnavailable(let deviceId, _, _) {
            // The device row exists; the watch has no gateway use for the token.
            store.pbxDeviceId = deviceId
            return .signedIn(deviceId: deviceId)
        } catch PbxApiClient.ApiError.httpError(let code, _) where code == 400 {
            store.deviceRegistrationRefused = true
            return .signedIn(deviceId: nil)
        } catch {
            return .signedIn(deviceId: nil)
        }
    }

    /// Log in with the stored account and save the JWT and ids.
    ///
    /// Throws `PbxSessionError.notSignedIn` without a request when there is no
    /// account or a refusal is already recorded; a 401 or 403 records the
    /// refusal (`needsPairing`) and throws the same. Other errors pass through.
    static func login(store: WatchAccountStore, api: PbxApiClient) async throws -> String {
        guard !store.needsPairing, let account = store.account else {
            throw PbxSessionError.notSignedIn
        }
        do {
            let response = try await api.extensionLogin(
                extensionNumber: account.extensionNumber, password: account.sipPassword,
                tenantDomain: account.tenantDomain)
            store.jwt = response.jwt
            store.extensionId = response.extensionId
            store.tenantId = response.tenantId
            return response.jwt
        } catch PbxApiClient.ApiError.httpError(let code, _) where code == 401 || code == 403 {
            store.jwt = nil
            store.needsPairing = true
            throw PbxSessionError.notSignedIn
        }
    }
}

/// The watch's PBX session: the stored JWT, and one relogin on a 401. A
/// relogin the PBX refuses means "set up again from your iPhone".
func makeWatchSession(store: WatchAccountStore, client: @escaping (String) -> PbxApiClient) -> PbxSession {
    PbxSession(dependencies: .init(
        storedToken: { store.needsPairing ? nil : store.jwt },
        login: {
            guard let account = store.account else { throw PbxSessionError.notSignedIn }
            return try await WatchSignIn.login(store: store, api: client(account.apiUrl))
        }))
}
