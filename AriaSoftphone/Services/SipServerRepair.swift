import AriaKit
import Foundation

/// Repairs iPhones set up by "Enter Manually" with the SIP server left empty.
///
/// Before 1.1.2 that stored the tenant domain (`acme.ariaroute.com`) as the
/// registrar, and the gateway was given it as `sip_registrar`. Aria tenant
/// domains have no DNS records (only `sip.ariaroute.com` publishes SIP SRV),
/// so the gateway could never register the phone and it never rang.
///
/// At launch, when the stored registrar is empty or the tenant domain, the PBX
/// is asked once (`/auth/provision`) which server to use; the answer is
/// stored, the device registered with the gateway again so `sip_registrar`
/// follows, and a paired watch sent the account again. A registrar that
/// differs from the domain was chosen on purpose and is never touched. Any
/// failure is logged and changes nothing; the next launch tries again.
@MainActor
struct SipServerRepair {
    typealias Provision = (_ apiUrl: String, _ domain: String, _ username: String, _ password: String)
        async throws -> PbxApiClient.ProvisionResponse

    /// The account (`user@domain`) the PBX already confirmed uses its domain
    /// as the SIP server, so it is not asked on every launch (each ask is a
    /// SIP-password attempt). Cleared by `AccountSettings.clear`.
    static let checkedKey = "sipServerChecked"

    enum Outcome: Equatable {
        case notNeeded
        case repaired(String)
        /// Nothing changed; tried again at the next launch.
        case failed
        /// The password could not be read (the Keychain before first
        /// unlock): tried again when the app next becomes active.
        case deferred
    }

    let defaults: UserDefaults
    let password: () -> String?
    let provision: Provision
    let reregister: () async throws -> Void
    let accountUpdated: () -> Void

    static var live: SipServerRepair {
        SipServerRepair(
            defaults: .standard,
            password: {
                // Locked (before first unlock) or missing: nothing to ask with.
                if case .value(let value) = KeychainStore.read(KeychainStore.sipPasswordKey) { return value }
                return nil
            },
            provision: { apiUrl, domain, username, password in
                try await PbxApiClient(baseUrl: apiUrl).provision(domain: domain, username: username, password: password)
            },
            reregister: {
                // As after a login: a fresh engine registers with the stored
                // registrar, so the gateway gets the new sip_registrar.
                await SipEngineManager.shared.reset()
                try await SipEngineManager.shared.ensureReadyAsync()
            },
            accountUpdated: { WatchPairingController.shared.accountUpdated() }
        )
    }

    /// Whether this process already asked (or is asking). One SIP-password
    /// attempt per launch at most, whatever the outcome, except a deferral.
    private static var settled = false

    /// At launch and whenever the app becomes active; runs at most once per
    /// launch.
    static func runOncePerLaunch() {
        guard !settled else { return }
        settled = true
        Task { @MainActor in
            if await live.run() == .deferred { settled = false }
        }
    }

    /// The registrar is the tenant domain, or empty (which means the domain).
    static func needsRepair(_ account: AccountSettings) -> Bool {
        let registrar = account.registrar.trimmingCharacters(in: .whitespaces).lowercased()
        return registrar.isEmpty || registrar == account.domain.lowercased()
    }

    private static func identity(_ account: AccountSettings) -> String {
        "\(account.username)@\(account.domain.lowercased())"
    }

    func run() async -> Outcome {
        let account = AccountSettings.load(from: defaults)
        guard account.isProvisioned, !account.apiUrl.isEmpty, Self.needsRepair(account),
              defaults.string(forKey: Self.checkedKey) != Self.identity(account) else {
            return .notNeeded
        }
        guard let password = password(), !password.isEmpty else {
            AppLog.shared.log("session", "SIP server check deferred: no password readable")
            return .deferred
        }

        let answer: PbxApiClient.ProvisionResponse
        do {
            answer = try await provision(account.apiUrl, account.domain, account.username, password)
        } catch {
            AppLog.shared.log("session", "SIP server check failed: \(error.localizedDescription)")
            return .failed
        }
        guard let server = ManualSetup.ResolvedServer(answer),
              isValidProvisioningDestination(apiUrl: account.apiUrl, server: server.host) else {
            AppLog.shared.log("session", "SIP server check: the PBX named no usable server")
            return .failed
        }

        // The account may have changed while the PBX answered (a new sign-in,
        // a sign-out): only the account that was asked about is updated.
        var current = AccountSettings.load(from: defaults)
        guard current.username == account.username, current.domain == account.domain,
              current.apiUrl == account.apiUrl, current.registrar == account.registrar else {
            return .notNeeded
        }

        if server.host == current.domain.lowercased() {
            // The domain is the server after all; remember, and leave it.
            defaults.set(Self.identity(current), forKey: Self.checkedKey)
            return .notNeeded
        }

        current.registrar = server.host
        if let port = server.port, let transport = server.transport {
            current.port = port
            current.transport = transport
        }
        current.save(to: defaults)
        defaults.set(Self.identity(current), forKey: Self.checkedKey)
        AppLog.shared.log("session", "SIP server set to \(server.host) (was the tenant domain)")

        accountUpdated()
        do {
            try await reregister()
        } catch {
            // The server is stored: the next restore registers with it.
            AppLog.shared.log("session", "Registering again after the SIP server change failed: \(error.localizedDescription)")
        }
        return .repaired(server.host)
    }
}
