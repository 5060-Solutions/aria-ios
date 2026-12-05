import Foundation

// The phone tells the PBX whether its paired Aria watch is connected, so the
// PBX can hold back ringing the watch while the phone is reachable. The server
// contract is provisional: every wire name for it lives in this file.

/// What the phone reports (`watch_connected` in the proximity body).
public struct WatchConnectedReport: Encodable, Equatable {
    /// The watch's registration id from `GET /me/devices`.
    public let deviceId: String
    public let connected: Bool
    /// How old the observation is, 0 to 120 seconds; omitted when nil.
    public let ageSecs: Int?

    public init(deviceId: String, connected: Bool, ageSecs: Int? = nil) {
        self.deviceId = deviceId
        self.connected = connected
        self.ageSecs = ageSecs.map { min(max($0, 0), 120) }
    }

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case connected
        case ageSecs = "age_secs"
    }
}

/// The PBX's echo of a report, read leniently: every field is optional.
public struct WatchConnectedAck: Decodable, Equatable {
    public let deviceId: String?
    public let connected: Bool?
    public let reportedAt: String?

    public init(deviceId: String?, connected: Bool?, reportedAt: String?) {
        self.deviceId = deviceId
        self.connected = connected
        self.reportedAt = reportedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try? container.decodeIfPresent(String.self, forKey: .deviceId)
        connected = try? container.decodeIfPresent(Bool.self, forKey: .connected)
        reportedAt = try? container.decodeIfPresent(String.self, forKey: .reportedAt)
    }

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case connected
        case reportedAt = "reported_at"
    }
}

public enum WatchConnectedError: Error, Equatable {
    /// 404 (unknown device) or 422 (not a phone, not a watch, age too big):
    /// resending the same report will not help.
    case rejected(Int)
}

extension PbxApiClient {
    /// POST /api/v1/me/devices/current/proximity?sip_instance=<urn>
    /// `{"watch_connected": {...}}` and nothing else, so the network and
    /// Bluetooth evidence the phone reported before is left alone.
    /// Returns the PBX's echo, nil when it sent none.
    @discardableResult
    public func reportWatchConnected(
        jwt: String, sipInstance: String, report: WatchConnectedReport
    ) async throws -> WatchConnectedAck? {
        let encoded = try JSONEncoder().encode(report)
        let inner = try JSONSerialization.jsonObject(with: encoded)
        let data: Data
        do {
            data = try await send(
                "POST",
                path: "/api/v1/me/devices/current/proximity",
                query: [URLQueryItem(name: "sip_instance", value: sipInstance)],
                body: ["watch_connected": inner],
                token: jwt
            )
        } catch ApiError.httpError(let code, _) where code == 404 || code == 422 {
            throw WatchConnectedError.rejected(code)
        }
        struct Envelope: Decodable {
            let watchConnected: WatchConnectedAck?
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                watchConnected = try? container.decodeIfPresent(WatchConnectedAck.self, forKey: .watchConnected)
            }
            enum CodingKeys: String, CodingKey { case watchConnected = "watch_connected" }
        }
        return (try? JSONDecoder().decode(Envelope.self, from: data))?.watchConnected
    }
}
