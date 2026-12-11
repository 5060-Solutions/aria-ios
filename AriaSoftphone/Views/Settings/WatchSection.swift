import AriaKit
import SwiftUI

/// The Settings "Apple Watch" group: always says where the watch stands (no
/// watch, Aria not installed, ready, setting up, set up) with the one action
/// that fits, and the "Set Up Watches Automatically" switch. Not shown where
/// WatchConnectivity isn't supported (iPad).
struct WatchSection: View {
    @ObservedObject private var controller = WatchPairingController.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if !FixtureMode.isActive && controller.section != .unsupported {
            SectionCard(title: Text("Apple Watch"), footer: footer) {
                stateRow
                RowDivider()
                ToggleRow(title: "Set Up Watches Automatically", systemImage: "wand.and.stars", isOn: Binding(
                    get: { controller.autoSetUp },
                    set: { controller.setAutoSetUp($0) }
                ))
                .accessibilityIdentifier("settings.watch.auto")
            }
        }
    }

    private var stateRow: some View {
        // At accessibility text sizes the action moves under the state.
        let stacked = dynamicTypeSize.isAccessibilitySize
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.xs))
            : AnyLayout(HStackLayout(spacing: Space.xs))
        return HStack(alignment: stacked ? .top : .center, spacing: Space.s) {
            Image(systemName: "applewatch")
                .foregroundStyle(AriaColor.primary)
                .frame(width: ComponentSize.rowIcon)
                .accessibilityHidden(true)
            layout {
                stateText
                    .ariaFont(.body)
                    .foregroundStyle(AriaColor.onSurface)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.watch.state")
                if !stacked { Spacer(minLength: Space.xs) }
                action
            }
        }
        .padding(.vertical, Space.xs)
        .frame(minHeight: ComponentSize.row)
    }

    private var stateText: Text {
        switch controller.section {
        case .unsupported, .noWatch: return Text("No Apple Watch paired")
        case .notInstalled: return Text("Apple Watch paired, Aria not installed")
        case .ready: return Text("Apple Watch ready")
        case .settingUp: return Text("Setting up…")
        case .setUp: return Text("Set up on Apple Watch")
        }
    }

    @ViewBuilder
    private var action: some View {
        switch controller.section {
        case .notInstalled:
            AriaButton("Open Watch App", kind: .plain) { WatchApp.open() }
                .accessibilityIdentifier("settings.watch.openWatchApp")
        case .ready:
            AriaButton("Set Up", kind: .plain) { controller.pair() }
                .accessibilityIdentifier("settings.watch.setUp")
        case .settingUp:
            // The text already says "Setting up…".
            ProgressView().accessibilityHidden(true)
        case .setUp:
            AriaButton("Remove", kind: .plain) { Task { await controller.remove() } }
                .accessibilityIdentifier("settings.watch.remove")
        case .unsupported, .noWatch:
            EmptyView()
        }
    }

    private var footer: Text? {
        switch controller.status {
        case .waitingForWatch:
            return Text("Open Aria on your watch to finish setting it up.")
        case .retrying:
            return Text("Your watch couldn't reach your phone system. It tries again when you open Aria on your watch.")
        case .paired:
            return nil
        case .failed(.signInFailed):
            return Text("Your watch couldn't sign in. Try again.")
        case .failed(.rejected):
            return Text("Your watch refused an old setup request. Try again.")
        case .failed(.network):
            // Not reached: a network failure keeps the pairing pending (`.retrying`).
            return nil
        case .noWatch where controller.section == .notInstalled:
            return Text("Install Aria from the Watch app on your iPhone.")
        case .failed(.platformUnsupported), .noWatch, .off:
            return nil
        }
    }
}

/// The iPhone's Watch app, where watch apps are installed.
enum WatchApp {
    /// Opens the Watch app. Not a documented URL: if it stops working
    /// nothing opens, and the hint next to the button still says what to do.
    static let url = URL(string: "itms-watchs://")

    @MainActor
    static func open() {
        guard let url else { return }
        UIApplication.shared.open(url) { opened in
            if !opened { AppLog.shared.log("Watch", "Could not open the Watch app") }
        }
    }
}
