import Foundation

/// A call of the user's, live on one of their devices (`GET /me/calls/active`).
public struct UserCall: Decodable, Identifiable, Equatable {
    public struct Remote: Decodable, Equatable {
        public let number: String?
        public let name: String?

        public init(number: String?, name: String?) {
            self.number = number
            self.name = name
        }
    }

    public struct Device: Decodable, Equatable {
        public let registrationId: String
        public let label: String?
        public let userAgent: String?
        public let transport: String?

        public init(registrationId: String, label: String?, userAgent: String?, transport: String?) {
            self.registrationId = registrationId
            self.label = label
            self.userAgent = userAgent
            self.transport = transport
        }

        enum CodingKeys: String, CodingKey {
            case registrationId = "registration_id"
            case label
            case userAgent = "user_agent"
            case transport
        }
    }

    public let id: String
    /// `active` or `held`.
    public let state: String
    /// `inbound` or `outbound`.
    public let direction: String
    public let remote: Remote
    public let startedAt: Date
    public let device: Device
    /// The Call-ID of that device's leg.
    public let sipCallId: String?

    public init(id: String, state: String, direction: String, remote: Remote, startedAt: Date,
                device: Device, sipCallId: String?) {
        self.id = id
        self.state = state
        self.direction = direction
        self.remote = remote
        self.startedAt = startedAt
        self.device = device
        self.sipCallId = sipCallId
    }

    enum CodingKeys: String, CodingKey {
        case id, state, direction, remote, device
        case startedAt = "started_at"
        case sipCallId = "sip_call_id"
    }
}
