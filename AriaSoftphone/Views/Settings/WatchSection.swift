import AriaKit
import SwiftUI

/// The Settings "Apple Watch" group: set Aria up on the paired watch. Shown
/// only while a paired watch has the Aria watch app, or Aria is set up on one.
struct WatchSection: View {
    @ObservedObject private var controller = WatchPairingController.shared

    var body: some View {
        if !FixtureMode.isActive && controller.showsSettingsSection {
            SectionCard(title: Text("Apple Watch"), footer: footer) {
                ToggleRow(title: "Add this watch", systemImage: "applewatch", isOn: Binding(
                    get: { isOn },
                    set: { on in
                        if on {
                            controller.pair()
                        } else {
                            Task { await controller.turnOff() }
                        }
                    }
                ))
                .accessibilityIdentifier("settings.watch")
            }
        }
    }

    private var isOn: Bool {
        switch controller.status {
        case .waitingForWatch, .retrying, .paired: return true
        case .noWatch, .off, .failed: return false
        }
    }

    private var footer: Text? {
        switch controller.status {
        case .waitingForWatch:
            return Text("Open Aria on your watch to finish setting it up.")
        case .retrying:
            return Text("Your watch couldn't reach your phone system. It tries again when you open Aria on your watch.")
        case .paired:
            return Text("Aria is set up on your Apple Watch.")
        case .failed(.signInFailed):
            return Text("Your watch couldn't sign in. Try again.")
        case .failed(.rejected):
            return Text("Your watch refused an old setup request. Try again.")
        case .failed(.network):
            // Not reached: a network failure keeps the pairing pending (`.retrying`).
            return nil
        case .failed(.platformUnsupported), .noWatch, .off:
            return nil
        }
    }
}
