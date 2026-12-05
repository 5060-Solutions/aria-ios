import SwiftUI

@main
struct AriaWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    private let state = WatchState.shared

    init() {
        PhoneLink.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            Group {
                switch state.status {
                case .ready:
                    // Home replaces this in the next step; settings is reached from it.
                    WatchSettingsView(state: state, pbx: WatchServices.pbx)
                case .needsPairing:
                    SetUpFromPhoneView(needsPairing: true)
                case .unpaired:
                    SetUpFromPhoneView()
                }
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                state.reload()
                PhoneLink.shared.retrySignInIfNeeded()
            }
        }
    }
}
