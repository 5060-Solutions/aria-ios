import SwiftUI

/// The first screen: every main action, and the gear to settings.
struct HomeView: View {
    let state: WatchState
    let pbx: WatchPBX

    var body: some View {
        NavigationStack {
            List {
                NavigationLink {
                    TalkOnHost(pbx: pbx) { onCall, onQuickCall in
                        KeypadView(onCall: onCall, onQuickCall: onQuickCall)
                    }
                } label: {
                    Label("Keypad", systemImage: "circle.grid.3x3.fill")
                }
                NavigationLink {
                    RecentsView(pbx: pbx, model: RecentsModel(
                        pbx: pbx, ownExtension: state.store.account?.extensionNumber ?? "",
                        seen: { UserDefaults.standard.set($0, forKey: "glance.recentsSeenAt") }))
                } label: {
                    Label("Recents", systemImage: "clock")
                }
            }
            .navigationTitle("Aria")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        WatchSettingsView(state: state, pbx: pbx)
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
            }
        }
    }
}
