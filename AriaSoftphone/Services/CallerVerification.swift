import AriaKit
import Foundation

// `CallerVerification` is in AriaKit; what the app calls each badge, and the
// setting that shows it, are here.

extension CallerVerification.Badge {
    var label: String {
        switch self {
        case .verified: return String(localized: "Verified caller")
        case .partial: return String(localized: "Partially verified")
        case .failed: return String(localized: "Caller ID could not be verified")
        }
    }
}

/// The opt-in: "Show caller verification". Off until the user turns it on.
enum CallerVerificationSetting {
    static let key = "showCallerVerification"

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key)
    }

    /// The badge to show for `verification`: nothing while the setting is off.
    static func badge(for verification: CallerVerification?, enabled: Bool) -> CallerVerification.Badge? {
        enabled ? verification?.badge : nil
    }

    /// CallKit's incoming screen has one text line for the caller, so the
    /// verdict goes after the name: "Ada · Verified caller". Unchanged while
    /// the setting is off or there is nothing to say.
    static func callKitName(_ name: String?, uri: String, verification: CallerVerification?, enabled: Bool) -> String? {
        guard let badge = badge(for: verification, enabled: enabled) else { return name }
        return "\(name ?? uri) · \(badge.label)"
    }
}
