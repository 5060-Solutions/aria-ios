import AriaKit
import Foundation
import WatchKit

/// Refreshes the glance from the PBX: one voicemail list and one recents
/// list, with no polling. Runs in the background refresh and when the app
/// opens.
struct GlanceRefresher {
    static let taskIdentifier = "aria.glance"
    static let interval: TimeInterval = 30 * 60

    let pbx: WatchPBX
    let store: GlanceStore
    let ownExtension: String
    /// False once the account the refresh started for is gone: its answers
    /// are dropped.
    let isCurrent: () -> Bool
    /// The phone's own outcomes for the PBX's records: a call answered on
    /// another device is not a missed call.
    let outcomes: () -> [String: RecentOutcome]

    init(pbx: WatchPBX, store: GlanceStore, ownExtension: String, isCurrent: @escaping () -> Bool = { true },
         outcomes: @escaping () -> [String: RecentOutcome] = { [:] }) {
        self.pbx = pbx
        self.store = store
        self.ownExtension = ownExtension
        self.isCurrent = isCurrent
        self.outcomes = outcomes
    }

    /// Fetches voicemail and recents; a part that fails keeps its stored value.
    @discardableResult
    func refresh() async -> WatchGlance {
        var unread: Int?
        var missed: Int?
        do {
            unread = try await pbx.voicemailMessages()?.filter { !$0.read }.count ?? 0
        } catch {}
        do {
            let calls = try await pbx.recentCalls(limit: RecentsModel.limit)
            missed = Recents.missed(in: Recents.from(calls, ownExtension: ownExtension, outcomes: outcomes()), since: store.recentsSeenAt)
        } catch {}
        store.update(when: isCurrent) { glance in
            if let unread { glance.unreadVoicemail = unread }
            if let missed { glance.missedCalls = missed }
            if unread != nil || missed != nil { glance.updatedAt = Date() }
        }
        return store.load()
    }

    /// Asks the system for a background refresh at a date, carrying userInfo.
    typealias Scheduler = (_ date: Date, _ userInfo: (NSSecureCoding & NSObjectProtocol)?) -> Void

    /// Asks the system for the next background refresh, 30 minutes out. The
    /// userInfo is the task identifier: SwiftUI's `.appRefresh(id)` handler
    /// only runs for a refresh scheduled with its id.
    static func scheduleNext(using schedule: Scheduler = systemScheduler) {
        schedule(Date(timeIntervalSinceNow: interval), taskIdentifier as NSString)
    }

    static let systemScheduler: Scheduler = { date, userInfo in
        WKApplication.shared().scheduleBackgroundRefresh(withPreferredDate: date, userInfo: userInfo) { _ in }
    }
}
