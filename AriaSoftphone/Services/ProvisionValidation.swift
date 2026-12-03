import Foundation

/// Field checks for a scanned provisioning code (`aria://provision?server=...`).
///
/// The same rules the desktop applies to its QR payload (`qr_account` and
/// `provision.rs`, aria #116) and the core applies to setup links: every field
/// that ends up in a SIP header or a network address is checked before
/// anything is stored, and a field that is wrong is an error, never a reason
/// to fall back to something weaker.
enum ProvisionField {
    /// A DNS name or IPv4 address, no port: letters, digits, dots and
    /// hyphens, not starting with a dot or a hyphen, at most 253 characters.
    static func isHost(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= 253
            && value.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-") }
            && !value.hasPrefix(".")
            && !value.hasPrefix("-")
    }

    /// The user part of a SIP URI without anything that would need escaping,
    /// at most 64 characters.
    static func isSipUser(_ value: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.!~*'()&=+$,;")
        return !value.isEmpty && value.utf8.count <= 64 && value.allSatisfy { allowed.contains($0) }
    }

    /// A voicemail access number: digits and `*#+`.
    static func isDialString(_ value: String) -> Bool {
        value.allSatisfy { "0123456789*#+".contains($0) } && value.utf8.count <= 32
    }

    static func hasNoControlCharacters(_ value: String) -> Bool {
        !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// Display text: control characters, quotes, backslashes and angle
    /// brackets dropped (a display name goes into a SIP quoted string), the
    /// length capped.
    static func cleanText(_ value: String, maxCharacters: Int = 100) -> String {
        String(
            value.unicodeScalars
                .filter { !CharacterSet.controlCharacters.contains($0) && !"\"\\<>".unicodeScalars.contains($0) }
                .prefix(maxCharacters)
                .map(Character.init)
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
