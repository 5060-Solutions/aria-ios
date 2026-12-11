import SwiftUI

/// The home-screen card for the Apple Watch: offers to set Aria up on a
/// paired watch that has the Aria watch app (when automatic setup is off or
/// the person said Not Now and the watch asked), shows the setup in progress
/// and confirms it, and offers to install Aria on a watch without it. Set Up
/// runs the same pairing as Settings; Not Now hides the card for this watch.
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
        case .done:
            VStack(alignment: .leading, spacing: Space.s) {
                label("Aria is set up on your Apple Watch.")
                HStack(spacing: Space.xs) {
                    if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    AriaButton("OK", kind: .plain) { controller.dismissConfirmation() }
                        .accessibilityIdentifier("watchSetup.ok")
                }
            }
        case .install:
            VStack(alignment: .leading, spacing: Space.s) {
                label("Get Aria on your Apple Watch")
                Text("Install it from the Watch app on your iPhone.")
                    .ariaFont(.bodySmall)
                    .foregroundStyle(AriaColor.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Space.xs) {
                    if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    AriaButton("Not Now", kind: .plain) { controller.notNowInstall() }
                        .accessibilityIdentifier("watchSetup.installNotNow")
                    AriaButton("Open Watch App", kind: .prominent) { WatchApp.open() }
                        .accessibilityIdentifier("watchSetup.openWatchApp")
                }
            }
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
