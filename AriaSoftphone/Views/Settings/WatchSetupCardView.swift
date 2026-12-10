import SwiftUI

/// The home-screen card offering to set Aria up on a paired Apple Watch that
/// has the Aria watch app. Set Up runs the same pairing as the Settings
/// switch; Not Now hides the card for this watch. Nothing pairs without a tap.
struct WatchSetupCardView: View {
    @ObservedObject private var controller = WatchPairingController.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if !FixtureMode.isActive, let card = controller.setupCard {
            content(card)
                .padding(Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassEffect(.regular, in: .rect(cornerRadius: Radius.card, style: .continuous))
                .padding(.horizontal, Space.screenMargin)
                .padding(.vertical, Space.xs)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("watchSetup.card")
        }
    }

    @ViewBuilder
    private func content(_ card: WatchSetupCard) -> some View {
        switch card {
        case .offer:
            VStack(alignment: .leading, spacing: Space.s) {
                label("Use Aria on your Apple Watch?")
                HStack(spacing: Space.xs) {
                    if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    buttons
                }
            }
        case .waiting:
            label("Open Aria on your watch to finish setting it up.")
        }
    }

    private func label(_ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: Space.s) {
            Image(systemName: "applewatch")
                .foregroundStyle(AriaColor.primary)
                .accessibilityHidden(true)
            Text(text)
                .ariaFont(.body)
                .foregroundStyle(AriaColor.onSurface)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var buttons: some View {
        HStack(spacing: Space.xs) {
            AriaButton("Not Now", kind: .plain) { controller.notNow() }
                .accessibilityIdentifier("watchSetup.notNow")
            AriaButton("Set Up", kind: .prominent) { controller.setUpFromCard() }
                .accessibilityIdentifier("watchSetup.setUp")
        }
    }
}
