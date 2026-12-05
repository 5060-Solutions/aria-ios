import Foundation

// Caller verification: whether the PBX could vouch for the caller ID of a call
// that arrived from a carrier.
//
// The PBX adds one header to the INVITE it sends to a device or the gateway,
// `X-Aria-Caller-Verification: <passed|failed|none>[; attest=A|B|C]`, and
// passes the result on in the push (`callerVerification` in the APNs body),
// in the call offer, and in the call records (`caller_verification`). This
// app reads it from the push and from the records; nothing is shown when the
// PBX sends nothing, and nothing is shown unless the user turned
// "Show caller verification" on. The app never looks at Identity,
// P-Attestation-Indicator or verstat: the PBX strips caller-supplied copies,
// and this is the only signal it vouches for.

public struct CallerVerification: Equatable, Codable {
    public enum Result: String, Codable {
        case passed, failed, none
    }

    /// The attestation level of a passed result (STIR/SHAKEN A, B or C).
    public enum Attestation: String, Codable {
        case a = "A", b = "B", c = "C"
    }

    /// What the app shows for a result.
    public enum Badge: Equatable {
        case verified, partial, failed

        public var systemImage: String {
            switch self {
            case .verified: return "checkmark.seal.fill"
            case .partial: return "checkmark.seal"
            case .failed: return "exclamationmark.triangle.fill"
            }
        }
    }

    public let result: Result
    /// Only ever set with `passed`.
    public let attest: Attestation?

    public init(result: Result, attest: Attestation? = nil) {
        self.result = result
        self.attest = result == .passed ? attest : nil
    }

    private enum CodingKeys: String, CodingKey {
        case result, attest
    }

    /// Lenient: an unknown result reads as `none` (no badge) and an unknown
    /// attestation as absent, so one new value never fails a page of records.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let result = (try container.decodeIfPresent(String.self, forKey: .result))
            .flatMap { Result(rawValue: $0.lowercased()) } ?? .none
        let attest = (try container.decodeIfPresent(String.self, forKey: .attest))
            .flatMap { Attestation(rawValue: $0.uppercased()) }
        self.init(result: result, attest: attest)
    }

    /// passed with A is verified; passed with B, C or no attestation is
    /// partial; failed says so; none shows nothing.
    public var badge: Badge? {
        switch result {
        case .passed: return attest == .a ? .verified : .partial
        case .failed: return .failed
        case .none: return nil
        }
    }

    /// From a push payload. APNs carries `callerVerification` as an object
    /// (`{"result":"passed","attest":"A"}`); FCM's data strings
    /// (`"callerVerification":"passed","callerAttest":"A"`) are read too, so
    /// both gateways' shapes mean the same. Anything else is absent.
    public static func parse(_ payload: [AnyHashable: Any]) -> CallerVerification? {
        let result: String?
        let attest: String?
        if let object = payload["callerVerification"] as? [String: Any] {
            result = object["result"] as? String
            attest = object["attest"] as? String
        } else if let text = payload["callerVerification"] as? String {
            result = text
            attest = payload["callerAttest"] as? String
        } else {
            return nil
        }
        guard let result, let parsed = Result(rawValue: result.lowercased()) else { return nil }
        return CallerVerification(result: parsed, attest: attest.flatMap { Attestation(rawValue: $0.uppercased()) })
    }
}
