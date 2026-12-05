import Foundation

/// What stops a reply from the watch before it is sent.
public enum QuickReplies {
    /// A reply longer than this many SMS segments is refused: the watch is for
    /// short answers.
    public static let maxSegments = 3

    public enum Problem: Equatable { case empty, tooLong, optedOut }

    public static func problem(body: String, optedOut: Bool) -> Problem? {
        if optedOut { return .optedOut }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }
        if SmsSegments(trimmed).segments > maxSegments { return .tooLong }
        return nil
    }

    /// An internal chat message is plain text, not SMS segments: this many
    /// characters at most.
    public static let chatMaxLength = 1000

    public static func chatProblem(body: String) -> Problem? {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }
        if trimmed.count > chatMaxLength { return .tooLong }
        return nil
    }
}
