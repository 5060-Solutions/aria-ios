import Foundation

/// Emergency numbers never go through the PBX from the watch: they are handed
/// to the system dialer with a `tel:` URL.
///
/// The list is the core's (`is_emergency_number`): 911, 112, 999 and 000,
/// after removing a `sip:`/`sips:`/`tel:` prefix, anything from `@` or `;`,
/// and spaces, dashes, dots and parentheses.
public enum EmergencyNumbers {
    public static let numbers: Set<String> = ["911", "112", "999", "000"]

    public static func isEmergency(_ dial: String) -> Bool {
        numbers.contains(userPart(dial).filter { !" \t-.()".contains($0) })
    }

    /// `tel:` for the digits of `dial`, or nil if there are none. Only digits
    /// survive, so nothing else reaches the dialer. Same as the iPhone's
    /// `EmergencyDialer.telURL`.
    public static func telURL(for dial: String) -> URL? {
        let digits = userPart(dial).filter { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return URL(string: "tel:\(digits)")
    }

    /// Trimmed, without a URI scheme and without a host or parameters.
    private static func userPart(_ dial: String) -> String {
        var value = dial.trimmingCharacters(in: .whitespacesAndNewlines)
        if let colon = value.firstIndex(of: ":"),
           ["sip", "sips", "tel"].contains(value[..<colon].lowercased()) {
            value = String(value[value.index(after: colon)...])
        }
        if let cut = value.firstIndex(where: { $0 == "@" || $0 == ";" }) {
            value = String(value[..<cut])
        }
        return value
    }
}
