import AriaKit
import SwiftUI

/// Settings "Caller verification": whether to show the PBX's verdict on the
/// caller ID of calls from outside. Off until the user turns it on.
struct CallerVerificationSection: View {
    @AppStorage(CallerVerificationSetting.key) private var showVerification = false

    var body: some View {
        SectionCard(
            title: Text("Caller verification"),
            footer: Text("When your phone system can check a caller's number, the incoming call and the call history say whether it was verified. Nothing is shown for calls it cannot check.")
        ) {
            ToggleRow(title: "Show caller verification", systemImage: "checkmark.seal", isOn: $showVerification)
                .accessibilityIdentifier("settings.callerVerification")
        }
    }
}

/// The verdict as one line: a seal and the words.
struct CallerVerificationLabel: View {
    let badge: CallerVerification.Badge

    var body: some View {
        Label(badge.label, systemImage: badge.systemImage)
            .ariaFont(.label)
            .accessibilityIdentifier("callerVerification.badge")
    }
}
