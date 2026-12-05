import AriaKit
import Foundation
import WidgetKit

/// Something the unread and missed counts can be written to.
protocol GlanceUpdating: AnyObject {
    func update(_ change: (inout WatchGlance) -> Void)
}

/// The glance in the App Group's UserDefaults, where the complication reads
/// it. Reloads the complication's timelines when a count changes.
final class GlanceStore: GlanceUpdating {
    static let shared = GlanceStore()
    static let recentsSeenKey = "glance.recentsSeenAt"

    private let defaults: UserDefaults
    private let reload: () -> Void
    private let lock = NSLock()

    /// - defaults: the App Group suite; the standard defaults when the group
    ///   is not available (a build without the entitlement).
    init(defaults: UserDefaults? = UserDefaults(suiteName: WatchGlance.appGroup),
         reload: @escaping () -> Void = { WidgetCenter.shared.reloadAllTimelines() }) {
        self.defaults = defaults ?? .standard
        self.reload = reload
    }

    func load() -> WatchGlance {
        WatchGlance.decode(defaults.data(forKey: WatchGlance.defaultsKey))
    }

    /// When the recents screen last showed the newest call: missed calls
    /// after this are the glance's missed count.
    var recentsSeenAt: Date? {
        get { defaults.object(forKey: Self.recentsSeenKey) as? Date }
        set { defaults.set(newValue, forKey: Self.recentsSeenKey) }
    }

    func update(_ change: (inout WatchGlance) -> Void) {
        update(when: { true }, change)
    }

    /// Writes only while `isCurrent` holds, checked under the same lock
    /// `clear` takes: a write from an account that was wiped meanwhile is
    /// dropped instead of landing after the clear.
    func update(when isCurrent: () -> Bool, _ change: (inout WatchGlance) -> Void) {
        lock.lock()
        guard isCurrent() else {
            lock.unlock()
            return
        }
        let before = load()
        var after = before
        change(&after)
        defaults.set(after.encoded(), forKey: WatchGlance.defaultsKey)
        lock.unlock()
        // The complication shows the counts only; a new time alone is no reason to redraw it.
        if after.unreadVoicemail != before.unreadVoicemail || after.missedCalls != before.missedCalls {
            reload()
        }
    }

    /// `recentsSeenAt`, only while `isCurrent` holds (see `update(when:_:)`).
    func setRecentsSeen(_ date: Date, when isCurrent: () -> Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard isCurrent() else { return }
        recentsSeenAt = date
    }

    /// Signed out: forget the counts and what was seen.
    func clear() {
        lock.lock()
        defaults.removeObject(forKey: Self.recentsSeenKey)
        lock.unlock()
        update { $0 = .empty }
    }
}

/// Glance writes on behalf of the account held when this was made. Once that
/// account is wiped or replaced they are dropped, so a late answer can't put
/// its counts back on the watch face.
final class AccountGlance: GlanceUpdating {
    private let glance: GlanceStore
    private let account: WatchAccountStore
    private let generation: Int64?

    init(glance: GlanceStore = .shared, account: WatchAccountStore) {
        self.glance = glance
        self.account = account
        generation = account.heldGeneration
    }

    /// The account this was made for is still the one held.
    func isCurrent() -> Bool {
        account.heldGeneration == generation
    }

    func update(_ change: (inout WatchGlance) -> Void) {
        glance.update(when: isCurrent, change)
    }

    /// The recents screen showed the newest call.
    func seen(_ date: Date) {
        glance.setRecentsSeen(date, when: isCurrent)
    }
}

