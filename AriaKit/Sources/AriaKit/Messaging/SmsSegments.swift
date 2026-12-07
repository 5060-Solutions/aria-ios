import Foundation

/// How many SMS segments a body takes, by the rules the server enforces:
/// GSM-7 is 160 characters, then 153 a part; anything else is UCS-2, 70, then
/// 67. At most `maxSegments`, and at most `maxBodyLength` characters.
public struct SmsSegments: Equatable {
    public enum Encoding: Equatable { case gsm7, ucs2 }

    public static let maxSegments = 10
    public static let maxBodyLength = 1600

    public let encoding: Encoding
    /// Code units used: GSM-7 septets (extension characters count twice) or
    /// UTF-16 units.
    public let units: Int
    public let segments: Int
    /// Units left in the segment in progress.
    public let remaining: Int

    public var isTooLong: Bool { segments > Self.maxSegments }

    public init(_ text: String) {
        let septets = Self.gsmLength(text)
        if let septets {
            encoding = .gsm7
            units = septets
            let (single, multi) = (160, 153)
            segments = septets == 0 ? 0 : (septets <= single ? 1 : (septets + multi - 1) / multi)
            let capacity = segments <= 1 ? single : segments * multi
            remaining = capacity - septets
        } else {
            encoding = .ucs2
            let count = text.utf16.count
            units = count
            let (single, multi) = (70, 67)
            segments = count == 0 ? 0 : (count <= single ? 1 : (count + multi - 1) / multi)
            let capacity = segments <= 1 ? single : segments * multi
            remaining = capacity - count
        }
    }

    private static let gsmBasic: Set<Unicode.Scalar> = Set(
        "@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà".unicodeScalars
    )
    private static let gsmExtension: Set<Unicode.Scalar> = Set("^{}\\[~]|€\u{0C}".unicodeScalars)

    /// Septets for a GSM-7 body, nil when any character forces UCS-2.
    private static func gsmLength(_ text: String) -> Int? {
        var total = 0
        // Scalars, not graphemes: "\r\n" is one Character but two GSM-7
        // characters, as the server counts them.
        for scalar in text.unicodeScalars {
            if gsmBasic.contains(scalar) {
                total += 1
            } else if gsmExtension.contains(scalar) {
                total += 2
            } else {
                return nil
            }
        }
        return total
    }
}
