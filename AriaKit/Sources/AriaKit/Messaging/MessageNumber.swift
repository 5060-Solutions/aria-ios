import Foundation

public enum MessageNumber {
    /// A typed number in the strict E.164 the send route requires
    /// (`+13035550100`), or nil. A bare 10-digit or 1-prefixed 11-digit
    /// number is North American, as the app's dialer reads it.
    public static func e164(_ typed: String) -> String? {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.filter(\.isASCIIDigit)
        if trimmed.hasPrefix("+") {
            return (8...15).contains(digits.count) ? "+" + digits : nil
        }
        switch digits.count {
        case 10: return "+1" + digits
        case 11 where digits.hasPrefix("1"): return "+" + digits
        default: return nil
        }
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
