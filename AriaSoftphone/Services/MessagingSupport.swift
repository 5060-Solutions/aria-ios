import AriaKit
import Foundation

// Helpers for texting: the server's live event, the push payload that opens
// a thread, and the read marks. Segment counting (`SmsSegments`) and number
// normalization (`MessageNumber`) are in AriaKit.

// MARK: - Live event

/// `{"type":"sms_received", ...}` from the API's event stream. It carries ids
/// only; the thread is fetched through the API.
struct SmsReceivedEvent: Equatable {
    let tenantId: String
    let didId: String
    let messageId: String
    let remoteNumber: String

    static func parse(_ text: String) -> SmsReceivedEvent? {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["type"] as? String == "sms_received",
              let tenantId = json["tenant_id"] as? String,
              let didId = json["did_id"] as? String,
              let messageId = json["message_id"] as? String else { return nil }
        return SmsReceivedEvent(tenantId: tenantId, didId: didId, messageId: messageId,
                                remoteNumber: json["remote_number"] as? String ?? "")
    }
}

// MARK: - Push payload

/// What a text-message notification opens: `{type: "sms", tenant_id, did_id,
/// remote_number, message_id}`.
struct SmsNotificationTarget: Equatable {
    let didId: String
    let remoteNumber: String

    /// Nil unless the payload is an `sms` one for the signed-in tenant, so a
    /// notification left over from another account opens nothing.
    static func parse(_ userInfo: [AnyHashable: Any], tenantId: String) -> SmsNotificationTarget? {
        func string(_ key: String) -> String? {
            (userInfo[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        guard string("type") == "sms",
              let pushedTenant = string("tenant_id"),
              !tenantId.isEmpty,
              pushedTenant.lowercased() == tenantId.lowercased(),
              let didId = string("did_id"),
              let remote = string("remote_number") else { return nil }
        return SmsNotificationTarget(didId: didId, remoteNumber: remote)
    }
}

// MARK: - Unread

/// Which conversations have text the person has not seen. The server keeps no
/// read state, so the device does: the time each conversation was last
/// opened. Text that predates the first run is taken as read.
struct MessageReadMarks {
    private let defaults: UserDefaults
    private let key = "messagingReadMarks"
    /// Conversations older than this (seconds since 1970) count as read.
    static let baselineKey = "messagingReadBaseline"
    private var baselineKey: String { Self.baselineKey }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: baselineKey) == nil {
            defaults.set(Date().timeIntervalSince1970, forKey: baselineKey)
        }
    }

    private func mark(_ didId: String, _ number: String) -> String { "\(didId)|\(number)" }

    func isUnread(didId: String, conversation: PbxApiClient.MessagingConversation) -> Bool {
        guard conversation.lastDirection == "inbound" else { return false }
        let marks = defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        let baseline = defaults.double(forKey: baselineKey)
        let seen = max(marks[mark(didId, conversation.remoteNumber)] ?? 0, baseline)
        return conversation.lastAt.timeIntervalSince1970 > seen
    }

    func markRead(didId: String, number: String, at date: Date = Date()) {
        var marks = defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        marks[mark(didId, number)] = date.timeIntervalSince1970
        defaults.set(marks, forKey: key)
    }

    func reset() {
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: baselineKey)
    }
}
