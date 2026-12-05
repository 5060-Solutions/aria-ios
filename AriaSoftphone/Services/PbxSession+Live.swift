import AriaKit
import Foundation

// The app's PBX session: the JWT in the Keychain, and a login with the
// provisioned extension's credentials.

extension PbxSession {
    static let shared = PbxSession(dependencies: .live)
}

extension PbxSession.Dependencies {
    static let live = PbxSession.Dependencies(
        storedToken: { KeychainStore.get(KeychainStore.jwtKey) },
        login: {
            let account = AccountSettings.load()
            guard !account.apiUrl.isEmpty, account.isProvisioned,
                  let password = KeychainStore.get(KeychainStore.sipPasswordKey),
                  !password.isEmpty else {
                throw PbxSessionError.notSignedIn
            }
            let result = try await PbxApiClient(baseUrl: account.apiUrl).extensionLogin(
                extensionNumber: account.username,
                password: password,
                tenantDomain: account.domain
            )
            KeychainStore.set(result.jwt, forKey: KeychainStore.jwtKey)
            return result.jwt
        }
    )
}
