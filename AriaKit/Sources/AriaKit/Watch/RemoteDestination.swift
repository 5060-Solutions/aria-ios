import Foundation

/// What `POST /me/calls` accepts as a destination.
public enum RemoteDestination {
    /// The longest number the PBX takes, in digits.
    public static let maxDigits = 32

    /// The destination as sent to the PBX: spaces, dashes, dots, parentheses
    /// and a `tel:` prefix removed, then only `^\+?[0-9]{1,32}$`. Nil for
    /// anything else (feature codes, SIP users, empty input).
    public static func normalize(_ input: String) -> String? {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("tel:") { value = String(value.dropFirst(4)) }
        value = value.filter { !" \t-.()".contains($0) }
        let digits = value.hasPrefix("+") ? value.dropFirst() : Substring(value)
        guard (1...maxDigits).contains(digits.count),
              digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return value
    }
}
