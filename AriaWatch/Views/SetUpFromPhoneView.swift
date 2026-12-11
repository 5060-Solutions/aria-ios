import SwiftUI

/// Shown until the iPhone app hands the watch an account, and when the PBX
/// refused the account the watch held (`needsPairing`).
struct SetUpFromPhoneView: View {
    var needsPairing = false

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                Image("AriaLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(height: 32)
                    .accessibilityHidden(true)
                Group {
                    if needsPairing {
                        Text("Set up again from your iPhone")
                    } else {
                        Text("Set up on your iPhone")
                    }
                }
                .font(.headline)
                .multilineTextAlignment(.center)
                Group {
                    if needsPairing {
                        Text("In the Aria app on your iPhone, open Settings and tap Set Up under Apple Watch.")
                    } else {
                        // This watch asked the iPhone: it sets the watch up on its own, or shows its setup card.
                        Text("Open Aria on your iPhone to finish setting up.")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }
        }
    }
}

#Preview {
    SetUpFromPhoneView()
}

#Preview("Needs pairing") {
    SetUpFromPhoneView(needsPairing: true)
}
