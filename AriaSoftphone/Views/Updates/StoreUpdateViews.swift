import SwiftUI

/// "A new version of Aria is available" above the tabs, with Not Now and
/// Update (the App Store page).
struct StoreUpdateBanner: View {
    @ObservedObject private var updates = StoreUpdates.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if updates.showsBanner {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(alignment: .top, spacing: Space.s) {
                    Image(systemName: "arrow.down.app")
                        .foregroundStyle(AriaColor.primary)
                        .accessibilityHidden(true)
                    Text("A new version of Aria is available")
                        .ariaFont(.body)
                        .foregroundStyle(AriaColor.onSurface)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: Space.xs) {
                    if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    AriaButton("Not Now", kind: .plain) { updates.dismissBanner() }
                        .accessibilityIdentifier("update.notNow")
                    AriaButton("Update", kind: .prominent) { updates.openAppStore() }
                        .accessibilityIdentifier("update.update")
                }
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: Radius.card, style: .continuous))
            .padding(.horizontal, Space.screenMargin)
            .padding(.vertical, Space.xs)
            .readableWidth()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("update.banner")
        }
    }
}

/// Covers the app when this version is below the published minimum and no
/// call is up. Emergency calls stay one tap away: they always go to the
/// phone's own dialer (`EmergencyDialer`), never over Aria.
struct UpdateRequiredView: View {
    @ObservedObject private var updates = StoreUpdates.shared
    @State private var confirmEmergency = false
    @State private var height: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(spacing: Space.l) {
                EmptyState(
                    systemImage: "arrow.down.app",
                    title: Text("Update Required"),
                    message: updates.requiredMessage.map { Text(verbatim: $0) }
                        ?? Text("This version of Aria is no longer supported. Update it from the App Store to keep using Aria."),
                    actionTitle: "Update",
                    action: { updates.openAppStore() }
                )
                .fixedSize(horizontal: false, vertical: true)
                AriaButton("Emergency Call", systemImage: "phone.fill", kind: .plain) { confirmEmergency = true }
                    .accessibilityIdentifier("update.emergency")
            }
            .padding(.vertical, Space.xxl)
            .frame(maxWidth: .infinity)
            // Centered when it fits; scrolls at the largest text sizes.
            .frame(minHeight: height)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .background(AriaColor.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("update.required")
        .confirmationDialog("Emergency Call", isPresented: $confirmEmergency, titleVisibility: .visible) {
            ForEach(EmergencyDialer.localNumbers(region: Locale.current.region?.identifier), id: \.self) { number in
                Button {
                    EmergencyDialer.handOff(number)
                } label: {
                    Text("Call \(number)")
                }
                .accessibilityIdentifier("update.emergency.\(number)")
            }
        }
    }
}
