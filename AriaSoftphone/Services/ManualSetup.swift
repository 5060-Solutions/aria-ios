import AriaKit
import Foundation

/// The manual sign-in form: what the user typed, checked before anything is
/// stored or sent.
///
/// The extension password is POSTed to the API URL, so that URL must be
/// HTTPS with a real host — the same rule the QR and setup-link paths follow
/// (`isValidProvisioningDestination`).
struct ManualSetup: Equatable {
    /// The tenant's SIP domain, e.g. `acme.ariaroute.com`.
    var domain = ""
    /// The SIP server; empty means "ask the PBX" (`resolveCredentials`).
    /// Never the tenant domain: Aria tenant domains have no DNS records, so
    /// a phone registering to one never registers and never rings.
    var server = ""
    var extensionNumber = ""
    var password = ""
    /// The PBX API; empty means `defaultApiUrl`.
    var apiUrl = ""

    static let defaultApiUrl = "https://api.ariaroute.com"

    enum Field: Hashable, CaseIterable {
        case domain, server, extensionNumber, password, apiUrl
    }

    enum Problem: Equatable {
        case required
        case invalidHost
        case invalidExtension
        case notHttps
        case invalidUrl

        var message: String {
            switch self {
            case .required: return String(localized: "Required")
            case .invalidHost: return String(localized: "Enter a host name, like pbx.example.com")
            case .invalidExtension: return String(localized: "Use digits, letters, or . - _ only")
            case .notHttps: return String(localized: "The API address must start with https://")
            case .invalidUrl: return String(localized: "Enter a full address, like https://api.example.com")
            }
        }
    }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A plain host name or IPv4 address: no scheme, port, path or spaces.
    static func isHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 253, !host.hasPrefix("."), !host.hasSuffix("."),
              !host.contains("..") else { return false }
        if isIPv4(host) { return true }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        let hostCharacters = host.unicodeScalars.allSatisfy { allowed.contains($0) }
        return hostCharacters && host.rangeOfCharacter(from: .letters) != nil
    }

    private static func isIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            guard let n = Int(part), part.count <= 3 else { return false }
            return (0...255).contains(n)
        }
    }

    /// SIP user characters, as the core accepts them in an extension.
    static func isExtension(_ value: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_+*#")
        return !value.isEmpty && value.count <= 64 && value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    var effectiveApiUrl: String {
        let typed = Self.trimmed(apiUrl)
        return typed.isEmpty ? Self.defaultApiUrl : typed
    }

    /// The server the user typed, lowercased; empty when left to the PBX.
    var typedServer: String {
        Self.trimmed(server).lowercased()
    }

    /// Why the PBX could not name the SIP server.
    enum LookupError: Error, Equatable {
        /// The PBX refused the extension and password.
        case rejected
        /// Too many tries with this extension; wait.
        case tooManyAttempts
        /// No usable answer: offline, a PBX error, or a server name that is
        /// not a host. The user enters the server instead.
        case serverUnknown

        /// The field to show the problem at.
        var field: Field {
            switch self {
            case .rejected, .tooManyAttempts: return .password
            case .serverUnknown: return .server
            }
        }

        var message: String {
            switch self {
            case .rejected:
                return String(localized: "The extension or password is incorrect.")
            case .tooManyAttempts:
                return String(localized: "Too many attempts. Wait a few minutes, then try again.")
            case .serverUnknown:
                return String(localized: "Couldn't get the SIP server from your PBX. Enter it under Advanced (for Aria, sip.ariaroute.com).")
            }
        }
    }

    typealias Provision = (_ domain: String, _ username: String, _ password: String) async throws
        -> PbxApiClient.ProvisionResponse

    /// The account to store. A server the user typed is kept as is; an empty
    /// one is asked of the PBX (`/auth/provision`), never taken to be the
    /// tenant domain. Throws `LookupError` when the PBX cannot say.
    func resolveCredentials(provision: Provision) async throws -> ProvisioningCredentials {
        guard isValid else { throw LookupError.serverUnknown }
        if !typedServer.isEmpty, let credentials = credentials() {
            return credentials
        }
        let answer: PbxApiClient.ProvisionResponse
        do {
            answer = try await provision(Self.trimmed(domain).lowercased(), Self.trimmed(extensionNumber), password)
        } catch PbxApiClient.ApiError.httpError(let status, _) where status == 401 || status == 403 {
            throw LookupError.rejected
        } catch PbxApiClient.ApiError.httpError(let status, _) where status == 429 {
            throw LookupError.tooManyAttempts
        } catch {
            throw LookupError.serverUnknown
        }
        guard let resolved = ResolvedServer(answer),
              let credentials = credentials(server: resolved) else {
            throw LookupError.serverUnknown
        }
        return credentials
    }

    /// A SIP server the PBX named, checked like one typed in. With a port, the
    /// PBX's transport comes with it (the port belongs to that transport).
    struct ResolvedServer: Equatable {
        let host: String
        let port: Int?
        let transport: String?

        init?(_ answer: PbxApiClient.ProvisionResponse) {
            let host = answer.sipServer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ManualSetup.isHost(host) else { return nil }
            self.host = host
            if let port = answer.sipPort, (1...Int(UInt16.max)).contains(port),
               isValidTransport(answer.sipTransport) {
                self.port = port
                self.transport = answer.sipTransport.lowercased()
            } else {
                // An SRV name (no port): the stored defaults stay.
                self.port = nil
                self.transport = nil
            }
        }
    }

    /// Every field that is wrong, and why. Empty when the form can be used.
    func problems() -> [Field: Problem] {
        var problems: [Field: Problem] = [:]
        let domain = Self.trimmed(domain)
        if domain.isEmpty {
            problems[.domain] = .required
        } else if !Self.isHost(domain) {
            problems[.domain] = .invalidHost
        }
        let server = Self.trimmed(server)
        if !server.isEmpty && !Self.isHost(server) {
            problems[.server] = .invalidHost
        }
        let ext = Self.trimmed(extensionNumber)
        if ext.isEmpty {
            problems[.extensionNumber] = .required
        } else if !Self.isExtension(ext) {
            problems[.extensionNumber] = .invalidExtension
        }
        if password.isEmpty {
            problems[.password] = .required
        }
        let api = effectiveApiUrl
        if let components = URLComponents(string: api), let scheme = components.scheme {
            if scheme.lowercased() != "https" {
                problems[.apiUrl] = .notHttps
            } else if components.user != nil || components.password != nil
                        || !Self.isHost(components.host ?? "") {
                problems[.apiUrl] = .invalidUrl
            }
        } else {
            problems[.apiUrl] = .invalidUrl
        }
        // The API address is checked against the server the account would
        // use; with none typed yet, against the domain, which is a host.
        if problems[.apiUrl] == nil, problems[.server] == nil, problems[.domain] == nil,
           !isValidProvisioningDestination(apiUrl: api, server: typedServer.isEmpty ? domain : typedServer) {
            problems[.apiUrl] = .invalidUrl
        }
        return problems
    }

    var isValid: Bool { problems().isEmpty }

    /// The account to store, in the shape a scanned QR code produces, so
    /// sign-in goes through the one path (`AccountSession.login`). Nil while
    /// the form is invalid, and while no server is known: an empty server is
    /// the PBX's to name (`resolveCredentials`).
    func credentials(server resolved: ResolvedServer? = nil) -> ProvisioningCredentials? {
        guard isValid else { return nil }
        let host = typedServer.isEmpty ? resolved?.host : typedServer
        guard let host, !host.isEmpty,
              isValidProvisioningDestination(apiUrl: effectiveApiUrl, server: host) else { return nil }
        let ext = Self.trimmed(extensionNumber)
        let fromPbx = typedServer.isEmpty ? resolved : nil
        return ProvisioningCredentials(
            server: host,
            port: fromPbx?.port ?? 5061,
            username: ext,
            password: password,
            displayName: ext,
            transport: fromPbx?.transport ?? AccountSettings.defaultTransport,
            voicemail: "",
            apiUrl: effectiveApiUrl,
            tenantDomain: Self.trimmed(domain).lowercased()
        )
    }
}
