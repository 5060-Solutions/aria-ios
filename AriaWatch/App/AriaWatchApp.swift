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
            root
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                state.reload()
                PhoneLink.shared.retrySignInIfNeeded()
                PhoneLink.shared.becameActive()
                GlanceRefresher.scheduleNext()
            }
        }
        .backgroundTask(.appRefresh(GlanceRefresher.taskIdentifier)) {
            await refreshGlance()
            GlanceRefresher.scheduleNext()
        }
    }

    /// The complication's numbers, from the system's background refresh.
    /// Signed out or in "Set up again": nothing to ask the PBX.
    private func refreshGlance() async {
        guard let account = WatchServices.store.account, WatchServices.store.jwt != nil,
              !WatchServices.store.needsPairing else { return }
        let store = WatchServices.store
        let glance = AccountGlance(account: store)
        await GlanceRefresher(pbx: WatchServices.pbx, store: .shared,
                              ownExtension: account.extensionNumber, isCurrent: glance.isCurrent,
                              outcomes: { store.heldAccountOutcomes }).refresh()
    }

    @ViewBuilder
    private var root: some View {
        #if DEBUG
        if WatchFixtures.enabled {
            HomeView(state: state, pbx: WatchFixtures.pbx)
        } else {
            screens
        }
        #else
        screens
        #endif
    }

    @ViewBuilder
    private var screens: some View {
        switch state.status {
        case .ready:
            HomeView(state: state, pbx: WatchServices.pbx)
                .id(state.generation)
        case .needsPairing:
            SetUpFromPhoneView(needsPairing: true)
        case .unpaired:
            SetUpFromPhoneView()
        }
    }
}
