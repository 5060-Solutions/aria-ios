import Foundation

/// What the watch face shows at a glance: unread voicemail and missed calls.
/// Written by the watch app, read by the complication; nothing else.
public struct WatchGlance: Codable, Equatable {
    public var unreadVoicemail: Int
    public var missedCalls: Int
    public var updatedAt: Date?

    public init(unreadVoicemail: Int, missedCalls: Int, updatedAt: Date?) {
        self.unreadVoicemail = unreadVoicemail
        self.missedCalls = missedCalls
        self.updatedAt = updatedAt
    }

    public static let empty = WatchGlance(unreadVoicemail: 0, missedCalls: 0, updatedAt: nil)

    /// The App Group the watch app and its complication share.
    public static let appGroup = "group.com.solutions5060.aria.watch"
    /// The key the glance is stored under in the group's UserDefaults.
    public static let defaultsKey = "glance"

    public func encoded() -> Data? { try? JSONEncoder().encode(self) }

    /// A stored glance; `.empty` for nothing or something unreadable.
    public static func decode(_ data: Data?) -> WatchGlance {
        guard let data, let glance = try? JSONDecoder().decode(WatchGlance.self, from: data) else {
            return .empty
        }
        return glance
    }
}

public enum GlanceText {
    /// Circular complication: voicemail + missed, "" when 0, "99+" above 99.
    public static func short(_ glance: WatchGlance) -> String {
        let total = max(glance.unreadVoicemail, 0) + max(glance.missedCalls, 0)
        if total == 0 { return "" }
        return total > 99 ? "99+" : String(total)
    }

    /// What VoiceOver reads for the complication: "2 unread voicemails,
    /// 1 missed call", leaving out a zero part. The caller supplies the
    /// localized, plural-aware phrases, so this stays free of any catalog.
    public static func accessibilitySummary(
        _ glance: WatchGlance,
        voicemail: (Int) -> String,
        missed: (Int) -> String,
        none: String
    ) -> String {
        var parts: [String] = []
        if glance.unreadVoicemail > 0 { parts.append(voicemail(glance.unreadVoicemail)) }
        if glance.missedCalls > 0 { parts.append(missed(glance.missedCalls)) }
        return parts.isEmpty ? none : parts.joined(separator: ", ")
    }
}
