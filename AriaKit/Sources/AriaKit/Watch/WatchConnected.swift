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
    /// Orders reports: strictly increasing per phone and watch across every
    /// report, true or false (see `WatchReportSeq`). The PBX ignores a report
    /// whose seq is not above the one it stored.
    public let seq: Int64

    public init(deviceId: String, connected: Bool, ageSecs: Int? = nil, seq: Int64) {
        self.deviceId = deviceId
        self.connected = connected
        self.ageSecs = ageSecs.map { min(max($0, 0), 120) }
        self.seq = seq
    }

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case connected
        case ageSecs = "age_secs"
        case seq
    }
}

/// Picks the next `seq` for a report: the clock in milliseconds, or one above
/// the last value when the clock has not moved past it (same millisecond, or a
/// clock that jumped backward). Pure, so the rule is testable without a clock.
public enum WatchReportSeq {
    /// The contract allows 1 through 2^53.
    public static let maximum: Int64 = 9_007_199_254_740_992

    /// `max(nowMillis, last + 1)`, clamped to 1...2^53. A `last` already at
    /// 2^53 returns 2^53 as-is; that cannot happen in practice, since 2^53
    /// milliseconds is about 285,000 years.
    public static func next(nowMillis: Int64, last: Int64) -> Int64 {
        let floor = min(max(last, 0), maximum - 1) + 1
        if last >= maximum { return maximum }
        return min(max(nowMillis, floor), maximum)
    }
}

/// The PBX's echo of a report, read leniently: every field is optional.
public struct WatchConnectedAck: Decodable, Equatable {
    public let deviceId: String?
    public let connected: Bool?
    public let reportedAt: String?
    /// The seq the PBX stored. After a stale report it is the stored one, not
    /// the one sent.
    public let seq: Int64?

    public init(deviceId: String?, connected: Bool?, reportedAt: String?, seq: Int64? = nil) {
        self.deviceId = deviceId
        self.connected = connected
        self.reportedAt = reportedAt
        self.seq = seq
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try? container.decodeIfPresent(String.self, forKey: .deviceId)
        connected = try? container.decodeIfPresent(Bool.self, forKey: .connected)
        reportedAt = try? container.decodeIfPresent(String.self, forKey: .reportedAt)
        seq = try? container.decodeIfPresent(Int64.self, forKey: .seq)
    }

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case connected
        case reportedAt = "reported_at"
        case seq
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
