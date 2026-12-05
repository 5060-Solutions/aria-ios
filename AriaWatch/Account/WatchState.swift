import Foundation
import Observation

enum WatchLineStatus: Equatable {
    case unpaired
    case needsPairing
    case ready
}

/// Whether the watch holds a signed-in account, for the root view.
@MainActor @Observable
final class WatchState {
    static let shared = WatchState(store: WatchServices.store)

    let store: WatchAccountStore
    private(set) var status: WatchLineStatus = .unpaired

    init(store: WatchAccountStore) {
        self.store = store
        reload()
    }

    /// Read the status again from the store.
    func reload() {
        if store.needsPairing {
            status = .needsPairing
        } else if store.account != nil, store.jwt != nil {
            status = .ready
        } else {
            status = .unpaired
        }
    }
}
