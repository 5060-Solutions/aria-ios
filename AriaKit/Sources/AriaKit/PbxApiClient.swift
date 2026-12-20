import Foundation

/// Client for the Aria Cloud PBX REST API.
///
/// Handles extension login + device registration, replacing the old
/// direct-to-gateway auth flow.
public class PbxApiClient {
    public let baseUrl: String
    /// `.shared` in the app; a session with a stub `URLProtocol` in tests.
    public let session: URLSession

    /// Sends one JSON API request in place of `session.data(for:delegate:)`.
    /// Tests only (`@testable import`): on watchOS a stub `URLProtocol` only
    /// sees GET requests. A transport must honor the redirect delegate.
    typealias Transport = (URLRequest, URLSessionTaskDelegate) async throws -> (Data, URLResponse)
    private var transport: Transport?

    public init(baseUrl: String, session: URLSession = .shared) {
        self.baseUrl = baseUrl.hasSuffix("/") ? String(baseUrl.dropLast()) : baseUrl
        self.session = session
    }

    /// A client whose requests go through `transport`. Tests only.
    /// `session` carries the downloads, which never go through `transport`.
    convenience init(baseUrl: String, session: URLSession = .shared, transport: @escaping Transport) {
        self.init(baseUrl: baseUrl, session: session)
        self.transport = transport
    }

    private func data(for request: URLRequest, delegate: URLSessionTaskDelegate) async throws -> (Data, URLResponse) {
        if let transport {
            return try await transport(request, delegate)
        }
        return try await session.data(for: request, delegate: delegate)
    }

    // MARK: - Response Types

    public struct LoginResponse {
        public let jwt: String
        public let extensionId: String
        public let tenantId: String
    }

    public struct DeviceResponse {
        public let deviceId: String
        public let sipDomain: String
        /// `udp`, `tcp` or `tls` — the transport `sipPort` belongs to. Empty
        /// from a PBX that predates the field.
        public let sipTransport: String
        public let sipPort: Int
        public let gatewayUrl: String
        public let gatewayToken: String
    }

    // MARK: - API Errors

    public enum ApiError: LocalizedError {
        case invalidURL
        case emptyResponse
        case httpError(statusCode: Int, message: String)
        case decodingError(String)
        /// Device registration stored the device but could not get a gateway
        /// token for it (502/503). Renew one for `deviceId`.
        case gatewayTokenUnavailable(deviceId: String, statusCode: Int, message: String)

        public var errorDescription: String? {
            switch self {
            case .invalidURL:
                return "Invalid API URL"
            case .emptyResponse:
                return "Empty response from server"
            case .httpError(let code, let message):
                return "Request failed (\(code)): \(message)"
            case .decodingError(let detail):
                return "Failed to parse response: \(detail)"
            case .gatewayTokenUnavailable(_, let code, let message):
                return "Request failed (\(code)): \(message)"
            }
        }
    }

    // MARK: - POST /api/v1/auth/extension-login

    public func extensionLogin(
        extensionNumber: String,
        password: String,
        tenantDomain: String
    ) async throws -> LoginResponse {
        let url = try buildURL(path: "/api/v1/auth/extension-login")

        let body: [String: Any] = [
            "extension_number": extensionNumber,
            "password": password,
            "tenant_domain": tenantDomain,
        ]

        let json = try await post(url: url, body: body, token: nil)

        guard let jwt = json["token"] as? String,
              let extensionId = json["extension_id"] as? String,
              let tenantId = json["tenant_id"] as? String else {
            throw ApiError.decodingError("Missing token, extension_id, or tenant_id")
        }

        return LoginResponse(jwt: jwt, extensionId: extensionId, tenantId: tenantId)
    }

    // MARK: - POST /api/v1/auth/provision

    /// The PBX's SIP settings for an extension. Same SIP-password rate limits
    /// as `extensionLogin`.
    public struct ProvisionResponse: Equatable {
        /// Where to send REGISTER: an SRV name (`sip.ariaroute.com`) or a
        /// host. Never empty.
        public let sipServer: String
        /// Absent when `sipServer` is an SRV name.
        public let sipPort: Int?
        public let sipDomain: String
        /// Lowercased; the transport `sipPort` belongs to.
        public let sipTransport: String
        public let displayName: String
        public let username: String

        public init(sipServer: String, sipPort: Int? = nil, sipDomain: String = "", sipTransport: String = "",
                    displayName: String = "", username: String = "") {
            self.sipServer = sipServer
            self.sipPort = sipPort
            self.sipDomain = sipDomain
            self.sipTransport = sipTransport
            self.displayName = displayName
            self.username = username
        }
    }

    /// Asks the PBX which SIP server a tenant's phones register with. The
    /// tenant domain is the SIP domain only: it has no DNS records of its own.
    public func provision(domain: String, username: String, password: String) async throws -> ProvisionResponse {
        let url = try buildURL(path: "/api/v1/auth/provision")
        let body: [String: Any] = [
            "domain": domain,
            "username": username,
            "password": password,
        ]
        let json = try await post(url: url, body: body, token: nil)
        let server = (json["sip_server"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !server.isEmpty else {
            throw ApiError.decodingError("Missing sip_server")
        }
        return ProvisionResponse(
            sipServer: server,
            sipPort: (json["sip_port"] as? NSNumber)?.intValue,
            sipDomain: json["sip_domain"] as? String ?? "",
            sipTransport: (json["sip_transport"] as? String ?? "").lowercased(),
            displayName: json["display_name"] as? String ?? "",
            username: json["username"] as? String ?? ""
        )
    }

    // MARK: - POST /api/v1/devices/register

    public func registerDevice(
        jwt: String,
        pushToken: String,
        platform: String,
        deviceName: String? = nil,
        appVersion: String? = nil,
        additionalLine: Bool = false
    ) async throws -> DeviceResponse {
        // An older PBX requires push_token and safely refuses this request.
        // Never retry an additional line as a primary token takeover.
        var body: [String: Any] = [
            (additionalLine ? "line_push_token" : "push_token"): pushToken,
            "platform": platform,
        ]
        // Only when something is left after sanitizing; never a user-assigned name.
        if let name = DeviceReport.sanitize(deviceName) {
            body["device_name"] = name
        }
        if let version = DeviceReport.sanitize(appVersion) {
            body["app_version"] = version
        }

        let data: Data
        do {
            data = try await send("POST", path: "/api/v1/devices/register", body: body, token: jwt)
        } catch ApiError.httpError(let code, let message) where code == 502 || code == 503 {
            // The device row exists; only its gateway token is missing. The
            // body names the device so the token can be renewed for it.
            if let deviceId = lastErrorBody?["device_id"] as? String, !deviceId.isEmpty {
                throw ApiError.gatewayTokenUnavailable(deviceId: deviceId, statusCode: code, message: message)
            }
            throw ApiError.httpError(statusCode: code, message: message)
        }
        return try Self.parseDeviceResponse(data)
    }

    public static func parseDeviceResponse(_ data: Data) throws -> DeviceResponse {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let deviceId = json["device_id"] as? String else {
            throw ApiError.decodingError("Missing device_id")
        }

        return DeviceResponse(
            deviceId: deviceId,
            sipDomain: json["sip_domain"] as? String ?? "",
            sipTransport: (json["sip_transport"] as? String ?? "").lowercased(),
            sipPort: json["sip_port"] as? Int ?? 0,
            gatewayUrl: json["gateway_url"] as? String ?? "",
            gatewayToken: json["gateway_token"] as? String ?? ""
        )
    }

    // MARK: - POST /api/v1/devices/{id}/gateway-token

    public struct GatewayTokenResponse: Decodable {
        public let gatewayToken: String
        public let expiresIn: Int?

        enum CodingKeys: String, CodingKey {
            case gatewayToken = "gateway_token"
            case expiresIn = "expires_in"
        }
    }

    /// A fresh push-gateway token for this device.
    public func renewGatewayToken(jwt: String, deviceId: String) async throws -> String {
        let data = try await send(
            "POST",
            path: "/api/v1/devices/\(try pathSegment(deviceId))/gateway-token",
            token: jwt
        )
        let response = try decode(GatewayTokenResponse.self, from: data)
        guard !response.gatewayToken.isEmpty else {
            throw ApiError.decodingError("Empty gateway_token")
        }
        return response.gatewayToken
    }

    // MARK: - PUT /api/v1/devices/{id}/push-token

    public func updatePushToken(jwt: String, deviceId: String, pushToken: String) async throws {
        _ = try await send(
            "PUT",
            path: "/api/v1/devices/\(try pathSegment(deviceId))/push-token",
            body: ["push_token": pushToken],
            token: jwt
        )
    }

    // MARK: - POST /api/v1/devices/unregister

    /// Removes a device everywhere. Throws only for a 401 (the session's to
    /// renew) and an unusable URL; every other result is an outcome.
    public func unregisterDevice(jwt: String, deviceId: String) async throws -> UnregisterOutcome {
        do {
            _ = try await send("POST", path: "/api/v1/devices/unregister", body: ["device_id": deviceId],
                               token: jwt)
            return .removed
        } catch ApiError.httpError(let code, let message) {
            switch code {
            case 401: throw ApiError.httpError(statusCode: code, message: message)
            case 404: return .removed
            case 400, 422: return .rejected(status: code)
            default: return .retry
            }
        } catch ApiError.invalidURL {
            throw ApiError.invalidURL
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // No answer (transport error, empty response): nothing changed.
            return .retry
        }
    }

    // MARK: - Voicemail
    //
    // Self-service routes: an extension-login JWT may read and manage the
    // mailbox of the extension it was issued for.

    public struct Identity: Decodable {
        /// The extension the credential acts as on self-service routes.
        public let actingExtension: String?
        /// The company's calling country (ISO 3166-1 alpha-2), when set.
        public let callingCountry: String?
        public let homeAreaCode: String?
        public let role: String?
        public let isSuperadmin: Bool?
        /// Optional capabilities the PBX offers this credential; absent on an
        /// older PBX.
        public let features: [String]?

        /// May read `calling/settings` (a tenant-admin route).
        public var isAdmin: Bool {
            isSuperadmin == true || ["superadmin", "tenant_admin", "admin", "reseller_admin"].contains(role ?? "")
        }

        enum CodingKeys: String, CodingKey {
            case actingExtension = "acting_extension"
            case callingCountry = "calling_country"
            case homeAreaCode = "home_area_code"
            case role
            case isSuperadmin = "is_superadmin"
            case features
        }
    }

    public struct VoicemailBox: Decodable {
        public let id: String
        /// Older servers omit this field.
        public let enabled: Bool?
    }

    public struct VoicemailMessage: Decodable, Identifiable, Equatable {
        public let id: String
        public let boxId: String
        public let callerId: String
        public let durationSecs: Int
        public var read: Bool
        public let createdAt: Date
        public let transcription: String?

        public init(id: String, boxId: String, callerId: String, durationSecs: Int, read: Bool,
                    createdAt: Date, transcription: String?) {
            self.id = id
            self.boxId = boxId
            self.callerId = callerId
            self.durationSecs = durationSecs
            self.read = read
            self.createdAt = createdAt
            self.transcription = transcription
        }

        enum CodingKeys: String, CodingKey {
            case id
            case boxId = "box_id"
            case callerId = "caller_id"
            case durationSecs = "duration_secs"
            case read
            case createdAt = "created_at"
            case transcription
        }
    }

    public struct MediaGrant: Decodable {
        public let token: String
        public let expiresIn: Int

        enum CodingKeys: String, CodingKey {
            case token
            case expiresIn = "expires_in"
        }
    }

    /// GET /api/v1/me
    public func identity(jwt: String) async throws -> Identity {
        let data = try await send("GET", path: "/api/v1/me", token: jwt)
        return try decode(Identity.self, from: data)
    }

    /// GET /api/v1/tenants/{tenant_id}/calling/settings, its `country`
    /// (ISO 3166-1 alpha-2). A tenant-admin route: a seat is refused.
    public func callingCountry(jwt: String, tenantId: String) async throws -> String? {
        let data = try await send("GET", path: "/api/v1/tenants/\(try pathSegment(tenantId))/calling/settings", token: jwt)
        struct Settings: Decodable { let country: String? }
        return try decode(Settings.self, from: data).country
    }

    /// GET /api/v1/extensions/{ext_id}/voicemail — nil when the extension
    /// has no mailbox.
    public func voicemailBox(jwt: String, extensionId: String) async throws -> VoicemailBox? {
        do {
            let data = try await send("GET", path: "/api/v1/extensions/\(try pathSegment(extensionId))/voicemail", token: jwt)
            let box = try decode(VoicemailBox.self, from: data)
            return box.enabled == false ? nil : box
        } catch ApiError.httpError(let code, _) where code == 404 || code == 403 {
            return nil
        }
    }

    /// GET /api/v1/voicemail/boxes/{box_id}/messages
    public func voicemailMessages(jwt: String, boxId: String, limit: Int = 200) async throws -> [VoicemailMessage] {
        let data = try await send(
            "GET",
            path: "/api/v1/voicemail/boxes/\(try pathSegment(boxId))/messages",
            query: [URLQueryItem(name: "limit", value: String(limit))],
            token: jwt
        )
        return try decode([VoicemailMessage].self, from: data)
    }

    /// PATCH /api/v1/voicemail/messages/{id}/read
    public func markVoicemailRead(jwt: String, messageId: String) async throws {
        _ = try await send("PATCH", path: "/api/v1/voicemail/messages/\(try pathSegment(messageId))/read", token: jwt)
    }

    /// DELETE /api/v1/voicemail/messages/{id}
    public func deleteVoicemail(jwt: String, messageId: String) async throws {
        _ = try await send("DELETE", path: "/api/v1/voicemail/messages/\(try pathSegment(messageId))", token: jwt)
    }

    /// Fetch a message's audio to a temporary file.
    ///
    /// Uses the server's short-lived, single-object grant in `?token=` rather
    /// than the session JWT: the audio route may redirect to a presigned
    /// object-store URL, and a bearer header must not follow it there.
    public func downloadVoicemailAudio(jwt: String, messageId: String) async throws -> URL {
        let segment = try pathSegment(messageId)
        let grantData = try await send("POST", path: "/api/v1/voicemail/messages/\(segment)/audio-grant", token: jwt)
        let grant = try decode(MediaGrant.self, from: grantData)

        let url = try buildURL(
            path: "/api/v1/voicemail/messages/\(segment)/audio",
            query: [URLQueryItem(name: "token", value: grant.token)]
        )
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let (tempURL, response) = try await session.download(for: request, delegate: RedirectPolicy(.signedGet))
        guard let http = response as? HTTPURLResponse else { throw ApiError.emptyResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw ApiError.httpError(statusCode: http.statusCode, message: "Audio unavailable")
        }

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicemail-\(segment)")
            .appendingPathExtension(Self.audioExtension(for: http.mimeType))
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        return destination
    }

    private static func audioExtension(for mimeType: String?) -> String {
        switch mimeType?.lowercased() {
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/mp4", "audio/x-m4a", "audio/aac": return "m4a"
        default: return "wav"
        }
    }

    // MARK: - Self-service: features, forwards, call records
    //
    // The extension-login JWT may read and change these for its own
    // extension only. `extensionId` is the extension's UUID (`/me`'s
    // `acting_extension`, or `extension_id` from the login).

    public struct ExtensionFeatures: Decodable, Equatable {
        public let doNotDisturb: Bool

        public init(doNotDisturb: Bool) { self.doNotDisturb = doNotDisturb }

        enum CodingKeys: String, CodingKey {
            case doNotDisturb = "do_not_disturb"
        }
    }

    /// GET /api/v1/extensions/{ext_id}/features. The PBX creates the row
    /// with its defaults on first read.
    public func features(jwt: String, extensionId: String) async throws -> ExtensionFeatures {
        let data = try await send("GET", path: "/api/v1/extensions/\(try pathSegment(extensionId))/features", token: jwt)
        return try decode(ExtensionFeatures.self, from: data)
    }

    /// PUT /api/v1/extensions/{ext_id}/features `{do_not_disturb}` → 204.
    /// Only DND: the call limit and hot-desking are the administrator's.
    public func setDoNotDisturb(jwt: String, extensionId: String, enabled: Bool) async throws {
        _ = try await send(
            "PUT",
            path: "/api/v1/extensions/\(try pathSegment(extensionId))/features",
            body: ["do_not_disturb": enabled],
            token: jwt
        )
    }

    public struct CallForward: Decodable, Identifiable, Equatable {
        public let id: String
        public let forwardType: ForwardType
        public let destination: String
        public let ringTimeoutSecs: Int
        public let enabled: Bool

        public init(id: String, forwardType: ForwardType, destination: String, ringTimeoutSecs: Int, enabled: Bool) {
            self.id = id
            self.forwardType = forwardType
            self.destination = destination
            self.ringTimeoutSecs = ringTimeoutSecs
            self.enabled = enabled
        }

        enum CodingKeys: String, CodingKey {
            case id
            case forwardType = "forward_type"
            case destination
            case ringTimeoutSecs = "ring_timeout_secs"
            case enabled
        }
    }

    /// The kinds of forward the PBX acts on; one of each per extension.
    public enum ForwardType: String, Codable, CaseIterable, Identifiable {
        case unconditional
        case busy
        case noAnswer = "no_answer"

        public var id: String { rawValue }
    }

    /// GET /api/v1/extensions/{ext_id}/forwards
    public func forwards(jwt: String, extensionId: String) async throws -> [CallForward] {
        let data = try await send("GET", path: "/api/v1/extensions/\(try pathSegment(extensionId))/forwards", token: jwt)
        return try decode([CallForward].self, from: data)
    }

    /// POST /api/v1/extensions/{ext_id}/forwards → 201 with the forward. A
    /// second forward of the same type is a 409; the PBX refuses feature
    /// codes, emergency numbers and destinations the calling profile cannot
    /// reach with a 422 whose message says why.
    public func createForward(
        jwt: String,
        extensionId: String,
        type: ForwardType,
        destination: String,
        ringTimeoutSecs: Int,
        enabled: Bool
    ) async throws -> CallForward {
        let data = try await send(
            "POST",
            path: "/api/v1/extensions/\(try pathSegment(extensionId))/forwards",
            body: [
                "forward_type": type.rawValue,
                "destination": destination,
                "ring_timeout_secs": ringTimeoutSecs,
                "enabled": enabled,
            ],
            token: jwt
        )
        return try decode(CallForward.self, from: data)
    }

    /// PUT /api/v1/forwards/{id}: a partial update; returns the forward.
    public func updateForward(
        jwt: String,
        id: String,
        destination: String? = nil,
        ringTimeoutSecs: Int? = nil,
        enabled: Bool? = nil
    ) async throws -> CallForward {
        var body: [String: Any] = [:]
        if let destination = destination { body["destination"] = destination }
        if let ringTimeoutSecs = ringTimeoutSecs { body["ring_timeout_secs"] = ringTimeoutSecs }
        if let enabled = enabled { body["enabled"] = enabled }
        let data = try await send("PUT", path: "/api/v1/forwards/\(try pathSegment(id))", body: body, token: jwt)
        return try decode(CallForward.self, from: data)
    }

    /// DELETE /api/v1/forwards/{id} → 204.
    public func deleteForward(jwt: String, id: String) async throws {
        _ = try await send("DELETE", path: "/api/v1/forwards/\(try pathSegment(id))", token: jwt)
    }

    /// One call from the PBX's records (`OwnCall`).
    public struct ServerCall: Decodable, Identifiable, Equatable {
        public let id: String
        /// `inbound`, `outbound` or `internal`.
        public let direction: String
        public let fromUri: String
        public let toUri: String
        public let fromNumber: String?
        public let fromName: String?
        public let toNumber: String?
        public let toName: String?
        /// `answered`, `no_answer`, `busy`, `failed`, `refused`, ...
        public let disposition: String
        public let startedAt: Date
        public let answeredAt: Date?
        public let endedAt: Date?
        public let durationSecs: Int
        /// The PBX's verdict on the caller ID of a carrier call, `null` or
        /// absent for any other call.
        public var callerVerification: CallerVerification? = nil

        public init(
            id: String, direction: String, fromUri: String, toUri: String,
            fromNumber: String?, fromName: String?, toNumber: String?, toName: String?,
            disposition: String, startedAt: Date, answeredAt: Date?, endedAt: Date?, durationSecs: Int,
            callerVerification: CallerVerification? = nil
        ) {
            self.id = id
            self.direction = direction
            self.fromUri = fromUri
            self.toUri = toUri
            self.fromNumber = fromNumber
            self.fromName = fromName
            self.toNumber = toNumber
            self.toName = toName
            self.disposition = disposition
            self.startedAt = startedAt
            self.answeredAt = answeredAt
            self.endedAt = endedAt
            self.durationSecs = durationSecs
            self.callerVerification = callerVerification
        }

        enum CodingKeys: String, CodingKey {
            case id, direction, disposition
            case callerVerification = "caller_verification"
            case fromUri = "from_uri"
            case toUri = "to_uri"
            case fromNumber = "from_number"
            case fromName = "from_name"
            case toNumber = "to_number"
            case toName = "to_name"
            case startedAt = "started_at"
            case answeredAt = "answered_at"
            case endedAt = "ended_at"
            case durationSecs = "duration_secs"
        }
    }

    /// GET /api/v1/extensions/{ext_id}/cdrs: the extension's calls, newest
    /// first. At most 200 per page.
    public func callRecords(jwt: String, extensionId: String, limit: Int = 100, offset: Int = 0) async throws -> [ServerCall] {
        let data = try await send(
            "GET",
            path: "/api/v1/extensions/\(try pathSegment(extensionId))/cdrs",
            query: [
                URLQueryItem(name: "limit", value: String(min(max(limit, 1), 200))),
                URLQueryItem(name: "offset", value: String(max(offset, 0))),
            ],
            token: jwt
        )
        return try decode([ServerCall].self, from: data)
    }

    // MARK: - Messaging (SMS/MMS)
    //
    // The same extension-login JWT as everything above: the messaging routes
    // take any role in the tenant, and the server limits a seat to the
    // inboxes assigned to it, directly or through a ring group.

    public struct MessagingInbox: Decodable, Identifiable, Equatable {
        public let didId: String
        public let number: String
        public let lastInboundAt: Date?
        public let enabled: Bool
        public var id: String { didId }

        public init(didId: String, number: String, lastInboundAt: Date?, enabled: Bool) {
            self.didId = didId
            self.number = number
            self.lastInboundAt = lastInboundAt
            self.enabled = enabled
        }

        enum CodingKeys: String, CodingKey {
            case didId = "did_id"
            case number
            case lastInboundAt = "last_inbound_at"
            case enabled
        }
    }

    public struct MessagingConversation: Decodable, Identifiable, Equatable {
        public let remoteNumber: String
        public let messageCount: Int
        public let lastBody: String
        public let lastDirection: String
        public let lastStatus: String
        public let lastAt: Date
        public let lastHasMedia: Bool
        public let optedOut: Bool
        public var id: String { remoteNumber }

        public init(remoteNumber: String, messageCount: Int, lastBody: String, lastDirection: String,
                    lastStatus: String, lastAt: Date, lastHasMedia: Bool, optedOut: Bool) {
            self.remoteNumber = remoteNumber
            self.messageCount = messageCount
            self.lastBody = lastBody
            self.lastDirection = lastDirection
            self.lastStatus = lastStatus
            self.lastAt = lastAt
            self.lastHasMedia = lastHasMedia
            self.optedOut = optedOut
        }

        enum CodingKeys: String, CodingKey {
            case remoteNumber = "remote_number"
            case messageCount = "message_count"
            case lastBody = "last_body"
            case lastDirection = "last_direction"
            case lastStatus = "last_status"
            case lastAt = "last_at"
            case lastHasMedia = "last_has_media"
            case optedOut = "opted_out"
        }
    }

    public struct MessagingAttachment: Decodable, Identifiable, Equatable {
        public let id: String
        public let contentType: String
        public let sizeBytes: Int

        public init(id: String, contentType: String, sizeBytes: Int) {
            self.id = id
            self.contentType = contentType
            self.sizeBytes = sizeBytes
        }

        enum CodingKeys: String, CodingKey {
            case id
            case contentType = "content_type"
            case sizeBytes = "size_bytes"
        }

        public var isImage: Bool { contentType.lowercased().hasPrefix("image/") }
    }

    public struct MessagingMessage: Decodable, Identifiable, Equatable {
        public let id: String
        public let direction: String
        public let body: String
        /// `pending`, `sent`, `delivered`, `failed` or `received`.
        public let status: String
        public let errorMessage: String?
        public let createdAt: Date
        public let remoteNumber: String
        public let attachments: [MessagingAttachment]

        public var isOutbound: Bool { direction == "outbound" }

        enum CodingKeys: String, CodingKey {
            case id, direction, body, status, attachments
            case errorMessage = "error_message"
            case createdAt = "created_at"
            case remoteNumber = "remote_number"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            direction = try c.decode(String.self, forKey: .direction)
            body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
            status = try c.decode(String.self, forKey: .status)
            errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
            createdAt = try c.decode(Date.self, forKey: .createdAt)
            remoteNumber = try c.decodeIfPresent(String.self, forKey: .remoteNumber) ?? ""
            attachments = try c.decodeIfPresent([MessagingAttachment].self, forKey: .attachments) ?? []
        }

        public init(id: String, direction: String, body: String, status: String, errorMessage: String? = nil,
             createdAt: Date, remoteNumber: String, attachments: [MessagingAttachment] = []) {
            self.id = id
            self.direction = direction
            self.body = body
            self.status = status
            self.errorMessage = errorMessage
            self.createdAt = createdAt
            self.remoteNumber = remoteNumber
            self.attachments = attachments
        }
    }

    public struct MessagingThread: Decodable, Equatable {
        public let remoteNumber: String
        public let optedOut: Bool
        /// Newest first, as the server sends them.
        public let messages: [MessagingMessage]

        public init(remoteNumber: String, optedOut: Bool, messages: [MessagingMessage]) {
            self.remoteNumber = remoteNumber
            self.optedOut = optedOut
            self.messages = messages
        }

        enum CodingKeys: String, CodingKey {
            case remoteNumber = "remote_number"
            case optedOut = "opted_out"
            case messages
        }
    }

    /// GET .../messaging/inboxes
    public func messagingInboxes(jwt: String, tenantId: String) async throws -> [MessagingInbox] {
        let data = try await send("GET", path: "/api/v1/tenants/\(try pathSegment(tenantId))/messaging/inboxes", token: jwt)
        return try decode([MessagingInbox].self, from: data)
    }

    /// GET .../messaging/inboxes/{did}/conversations
    public func messagingConversations(jwt: String, tenantId: String, didId: String,
                                limit: Int = 200) async throws -> [MessagingConversation] {
        let data = try await send(
            "GET",
            path: "/api/v1/tenants/\(try pathSegment(tenantId))/messaging/inboxes/\(try pathSegment(didId))/conversations",
            query: [URLQueryItem(name: "limit", value: String(limit))],
            token: jwt
        )
        return try decode([MessagingConversation].self, from: data)
    }

    /// GET .../messaging/inboxes/{did}/conversations/{number}
    public func messagingThread(jwt: String, tenantId: String, didId: String, number: String,
                         limit: Int = 200) async throws -> MessagingThread {
        // `+` is legal in a path but a number may also hold spaces or
        // parentheses; encode it as one segment.
        guard let segment = number.addingPercentEncoding(withAllowedCharacters: Self.pathSegmentAllowed),
              !segment.isEmpty else { throw ApiError.invalidURL }
        let data = try await send(
            "GET",
            path: "/api/v1/tenants/\(try pathSegment(tenantId))/messaging/inboxes/\(try pathSegment(didId))/conversations/\(segment)",
            query: [URLQueryItem(name: "limit", value: String(limit))],
            token: jwt
        )
        return try decode(MessagingThread.self, from: data)
    }

    /// POST .../messaging/inboxes/{did}/messages. A retry that reuses
    /// `idempotencyKey` returns the first message instead of sending again.
    public func sendMessage(jwt: String, tenantId: String, didId: String, to: String, body: String,
                     attachmentIds: [String], idempotencyKey: String) async throws -> MessagingMessage {
        var payload: [String: Any] = ["to": to, "body": body]
        if !attachmentIds.isEmpty { payload["attachment_ids"] = attachmentIds }
        let data = try await send(
            "POST",
            path: "/api/v1/tenants/\(try pathSegment(tenantId))/messaging/inboxes/\(try pathSegment(didId))/messages",
            body: payload,
            headers: ["Idempotency-Key": idempotencyKey],
            token: jwt
        )
        return try decode(MessagingMessage.self, from: data)
    }

    /// POST .../messaging/attachments (multipart `file`).
    public func uploadMessagingAttachment(jwt: String, tenantId: String, data fileData: Data, filename: String,
                                   contentType: String) async throws -> MessagingAttachment {
        let boundary = "aria-\(UUID().uuidString)"
        var body = Data()
        func append(_ string: String) { body.append(Data(string.utf8)) }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n")
        append("Content-Type: \(contentType)\r\n\r\n")
        body.append(fileData)
        append("\r\n--\(boundary)--\r\n")
        let response = try await send(
            "POST",
            path: "/api/v1/tenants/\(try pathSegment(tenantId))/messaging/attachments",
            rawBody: (body, "multipart/form-data; boundary=\(boundary)"),
            token: jwt
        )
        return try decode(MessagingAttachment.self, from: response)
    }

    /// GET .../messaging/attachments/{id}: the file's bytes.
    public func messagingAttachmentData(jwt: String, tenantId: String, attachmentId: String) async throws -> Data {
        try await send(
            "GET",
            path: "/api/v1/tenants/\(try pathSegment(tenantId))/messaging/attachments/\(try pathSegment(attachmentId))",
            headers: ["Accept": "*/*"],
            followsSignedRedirect: true,
            token: jwt
        )
    }

    /// The event stream's URL: the API's, over wss. The session JWT goes in
    /// the `Authorization` header of the upgrade, never in the URL.
    public func eventStreamURL() throws -> URL {
        guard var components = URLComponents(string: baseUrl + "/api/v1/ws") else { throw ApiError.invalidURL }
        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        default: throw ApiError.invalidURL
        }
        guard let url = components.url else { throw ApiError.invalidURL }
        return url
    }

    private static let pathSegmentAllowed: CharacterSet = {
        CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.~"))
    }()

    // MARK: - Helpers

    /// Ids come from the server, but they still go into a path: refuse
    /// anything that is not a plain token rather than let it change the route.
    public func pathSegment(_ value: String) throws -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard !value.isEmpty, value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw ApiError.invalidURL
        }
        return value
    }

    private func buildURL(path: String, query: [URLQueryItem]) throws -> URL {
        guard var components = URLComponents(string: baseUrl + path) else {
            throw ApiError.invalidURL
        }
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw ApiError.invalidURL }
        return url
    }

    public func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try Self.jsonDecoder.decode(type, from: data)
        } catch {
            throw ApiError.decodingError(String(describing: error))
        }
    }

    /// chrono serializes timestamps as RFC 3339, with or without fractional
    /// seconds.
    public static let jsonDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: string) { return date }
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            if let date = plain.date(from: string) { return date }
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Invalid date: \(string)"
            )
        }
        return decoder
    }()

    /// The JSON body of the last non-2xx response from `send`, for routes
    /// whose errors carry fields beyond the message.
    public private(set) var lastErrorBody: [String: Any]?

    /// Send a request and return the body of a 2xx response.
    public func send(
        _ method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: [String: Any]? = nil,
        headers: [String: String] = [:],
        rawBody: (data: Data, contentType: String)? = nil,
        followsSignedRedirect: Bool = false,
        token: String?
    ) async throws -> Data {
        var request = URLRequest(url: try buildURL(path: path, query: query))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body = body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        if let rawBody {
            request.setValue(rawBody.contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = rawBody.data
        }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.timeoutInterval = 15
        if let token = token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        // A request with a body is never redirected (a 307 or 308 would send
        // the body, and its bearer token, to wherever the redirect points).
        // Only a download that is meant to land on signed storage (voicemail
        // audio, MMS attachments) may follow one, as a GET to https and without
        // the bearer token. Every JSON API call stops at the redirect.
        let policy: RedirectPolicy = method == "GET" && followsSignedRedirect
            ? RedirectPolicy(.signedGet) : RedirectPolicy(.never)
        let (data, response) = try await self.data(for: request, delegate: policy)
        guard let http = response as? HTTPURLResponse else {
            throw ApiError.emptyResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            lastErrorBody = json
            let message = json?["error"] as? String ?? String(data: data, encoding: .utf8) ?? ""
            throw ApiError.httpError(statusCode: http.statusCode, message: message)
        }
        return data
    }

    /// Send `request` without following any redirect and return whatever
    /// status came back, for routes whose non-2xx answers (304, 404) are
    /// outcomes rather than errors. The caller sets the token.
    /// With the shared session, these go through `uncachedSession`: the
    /// company directory and its photos must not land in the system's URL
    /// cache, unsealed and outliving sign-out.
    func exchange(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        if transport == nil, session === URLSession.shared {
            (data, response) = try await Self.uncachedSession.data(for: request, delegate: RedirectPolicy(.never))
        } else {
            (data, response) = try await self.data(for: request, delegate: RedirectPolicy(.never))
        }
        guard let http = response as? HTTPURLResponse else { throw ApiError.emptyResponse }
        return (data, http)
    }

    /// A session that neither reads nor writes any URL cache.
    static let uncachedSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: configuration)
    }()

    private func buildURL(path: String) throws -> URL {
        guard let url = URL(string: baseUrl + path) else {
            throw ApiError.invalidURL
        }
        return url
    }

    @discardableResult
    private func post(url: URL, body: [String: Any], token: String?) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15

        if let token = token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        // The extension login and provision (the SIP password in the body)
        // never follow a redirect, whatever the status.
        let (data, response) = try await self.data(for: request, delegate: RedirectPolicy(.never))

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ApiError.emptyResponse
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if httpResponse.statusCode >= 200 && httpResponse.statusCode < 300 {
                return [:]
            }
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            throw ApiError.httpError(statusCode: httpResponse.statusCode, message: bodyText)
        }

        guard httpResponse.statusCode >= 200 && httpResponse.statusCode < 300 else {
            let errorMsg = json["error"] as? String ?? String(data: data, encoding: .utf8) ?? "Unknown error"
            throw ApiError.httpError(statusCode: httpResponse.statusCode, message: errorMsg)
        }

        return json
    }
}

// MARK: - Calls on the user's devices (call move)

extension PbxApiClient {
    /// GET /api/v1/me/calls/active
    public func activeCalls(jwt: String) async throws -> [UserCall] {
        let data = try await send("GET", path: "/api/v1/me/calls/active", token: jwt)
        return try decode([UserCall].self, from: data)
    }

    /// GET /api/v1/me/devices
    public func userDevices(jwt: String) async throws -> [UserDevice] {
        let data = try await send("GET", path: "/api/v1/me/devices", token: jwt)
        return try decode([UserDevice].self, from: data)
    }

    /// GET /api/v1/me/devices/current?sip_instance=<urn>: this phone's own
    /// registration.
    public func currentDevice(jwt: String, sipInstance: String) async throws -> UserDevice {
        let data = try await send(
            "GET",
            path: "/api/v1/me/devices/current",
            query: [URLQueryItem(name: "sip_instance", value: sipInstance)],
            token: jwt
        )
        return try decode(UserDevice.self, from: data)
    }

    /// POST /api/v1/me/calls/{id}/move → 202 `{move_id}`. 404: not the
    /// user's call; 409: not answered or in a transfer; 422: device unknown
    /// or offline.
    public func moveCall(jwt: String, callId: String, toRegistrationId: String) async throws -> String {
        let data = try await send(
            "POST",
            path: "/api/v1/me/calls/\(try pathSegment(callId))/move",
            body: ["to_registration_id": toRegistrationId],
            token: jwt
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let moveId = json["move_id"] as? String, !moveId.isEmpty else {
            throw ApiError.decodingError("Missing move_id")
        }
        return moveId
    }

    /// GET /api/v1/me/moves/{move_id}: `pending`, `ringing`, `moved` or
    /// `failed` (with a `detail`).
    public func moveStatus(jwt: String, moveId: String) async throws -> MoveStatus {
        let data = try await send("GET", path: "/api/v1/me/moves/\(try pathSegment(moveId))", token: jwt)
        return try decode(MoveStatus.self, from: data)
    }
}

extension PbxApiClient.Identity {
    /// The PBX offers Hold for me to this credential. Every Hold for me
    /// surface is hidden unless this is true.
    public var holdForMe: Bool { features?.contains("hold_for_me") == true }
}
