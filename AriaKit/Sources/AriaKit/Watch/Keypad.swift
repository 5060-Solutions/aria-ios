import Foundation

/// The digits typed on the watch's keypad.
public enum Keypad {
    public static let maxLength = 32

    /// `current` with `key` added: 0-9, `*` and `#` anywhere, `+` only first;
    /// anything else, or a full number, changes nothing.
    public static func append(_ current: String, _ key: Character) -> String {
        guard current.count < maxLength else { return current }
        switch key {
        case "0"..."9", "*", "#":
            return current + String(key)
        case "+":
            return current.isEmpty ? "+" : current
        default:
            return current
        }
    }

    public static func backspace(_ current: String) -> String {
        String(current.dropLast())
    }
}
