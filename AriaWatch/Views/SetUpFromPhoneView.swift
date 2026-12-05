import SwiftUI

/// Shown until the iPhone app hands the watch an account.
struct SetUpFromPhoneView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                Image("AriaLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(height: 32)
                    .accessibilityHidden(true)
                Text("Set up Aria on your iPhone")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("In the Aria app on your iPhone, open Settings and turn on Apple Watch.")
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
