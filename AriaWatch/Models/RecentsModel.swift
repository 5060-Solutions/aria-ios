import AriaKit
import Foundation
import Observation

/// The recent calls list: loaded when the screen shows, never polled.
@MainActor @Observable
final class RecentsModel {
    enum State: Equatable {
        case loading
        case loaded([RecentCall])
        case failed(String)
    }

    static let limit = 50

    private(set) var state: State = .loading
    let ownExtension: String
    private let pbx: WatchPBX
    private let seen: (Date) -> Void
    private let sessionEnded: @MainActor () -> Void
    private let glance: GlanceUpdating?
    private let outcomes: () -> [String: RecentOutcome]

    /// - seen: told the newest call's time once the list is on screen.
    /// - sessionEnded: called when the PBX refused the watch's sign-in, so the
    ///   root view can switch to "Set up again".
    /// - glance: told there are no missed calls left unseen once the list is
    ///   on screen, for the complication.
    /// - outcomes: the phone's own outcomes for the PBX's records, by record id
    ///   (`WatchAccountStore.heldAccountOutcomes`).
    init(pbx: WatchPBX, ownExtension: String, seen: @escaping (Date) -> Void,
         glance: GlanceUpdating? = nil,
         outcomes: @escaping () -> [String: RecentOutcome] = { [:] },
         sessionEnded: @escaping @MainActor () -> Void = { WatchState.shared.reload() }) {
        self.pbx = pbx
        self.ownExtension = ownExtension
        self.seen = seen
        self.glance = glance
        self.outcomes = outcomes
        self.sessionEnded = sessionEnded
    }

    func refresh() async {
        do {
            let calls = try await pbx.recentCalls(limit: Self.limit)
            let recents = Recents.from(calls, ownExtension: ownExtension, outcomes: outcomes())
            state = .loaded(recents)
            if let newest = recents.map(\.startedAt).max() { seen(newest) }
            glance?.update { $0.missedCalls = 0; $0.updatedAt = Date() }
        } catch {
            if case PbxSessionError.notSignedIn = error { sessionEnded() }
            state = .failed(String(localized: "Couldn't load. Tap to try again."))
        }
    }
}
