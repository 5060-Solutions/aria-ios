import Foundation

// "Call from another device" on the PBX: `POST /me/calls` rings one of the
// user's other devices and has it dial a number; the status route follows it.

// MARK: - Wire

extension PbxApiClient {
    /// How a call placed from a device is going (`GET /tenants/{tid}/calls/{id}`).
    public struct OriginatedCallStatus: Equatable {
        public enum State: String { case pending, ringing, connected, failed, expired }
        public let status: State
        public let detail: String?

        public init(status: State, detail: String?) {
            self.status = status
            self.detail = detail
        }

        /// The one place the status response is read (a `ClickCall`: top-level
        /// `status` and a nullable `detail`). A missing or unknown status is
        /// `OriginateError.unknownStatus`, never a quiet default.
        public static func parse(_ data: Data) throws -> OriginatedCallStatus {
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let raw = json["status"] as? String,
                  let state = State(rawValue: raw) else { throw OriginateError.unknownStatus }
            return OriginatedCallStatus(status: state, detail: json["detail"] as? String)
        }
    }

    /// POST /api/v1/me/calls → 201 `{call_id}`.
    ///
    /// 400 malformed; 403 no extension; 404 not your device; 409 the device is
    /// offline or cannot place calls; 422 calling rules (emergency numbers
    /// included); 429 limits.
    public func placeCall(jwt: String, destination: String, deviceId: String) async throws -> String {
        let data = try await send(
            "POST",
            path: "/api/v1/me/calls",
            body: ["destination": destination, "device_id": deviceId],
            token: jwt
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let callId = json["call_id"] as? String, !callId.isEmpty else {
            throw ApiError.decodingError("Missing call_id")
        }
        return callId
    }

    /// GET /api/v1/tenants/{tid}/calls/{call_id}.
    public func originatedCallStatus(jwt: String, tenantId: String, callId: String) async throws -> OriginatedCallStatus {
        let data = try await send(
            "GET",
            path: "/api/v1/tenants/\(try pathSegment(tenantId))/calls/\(try pathSegment(callId))",
            token: jwt
        )
        return try OriginatedCallStatus.parse(data)
    }
}
