import Foundation

/// One of the user's registered devices (`GET /me/devices`).
public struct UserDevice: Decodable, Identifiable, Equatable {
    public let registrationId: String
    public let label: String?
    public let userAgent: String?
    public let transport: String?
    public let online: Bool
    /// The PBX can ring this device and have it dial a number
    /// (`can_place_calls`); false when the PBX does not say.
    public let canPlaceCalls: Bool

    public var id: String { registrationId }

    public init(registrationId: String, label: String?, userAgent: String?, transport: String?,
                online: Bool, canPlaceCalls: Bool = false) {
        self.registrationId = registrationId
        self.label = label
        self.userAgent = userAgent
        self.transport = transport
        self.online = online
        self.canPlaceCalls = canPlaceCalls
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        registrationId = try container.decode(String.self, forKey: .registrationId)
        label = try container.decodeIfPresent(String.self, forKey: .label)
        userAgent = try container.decodeIfPresent(String.self, forKey: .userAgent)
        transport = try container.decodeIfPresent(String.self, forKey: .transport)
        online = try container.decode(Bool.self, forKey: .online)
        canPlaceCalls = try container.decodeIfPresent(Bool.self, forKey: .canPlaceCalls) ?? false
    }

    /// A phone running an Aria app, as far as its label and user agent say.
    /// Only such a device is told "Answer on your phone": a desk phone
    /// dials without being answered.
    public var isPhone: Bool {
        let text = [label, userAgent].compactMap { $0 }.joined(separator: " ").lowercased()
        return ["iphone", "android", "ios", "mobile"].contains { text.contains($0) }
    }

    enum CodingKeys: String, CodingKey {
        case registrationId = "registration_id"
        case label
        case userAgent = "user_agent"
        case transport
        case online
        case canPlaceCalls = "can_place_calls"
    }
}
