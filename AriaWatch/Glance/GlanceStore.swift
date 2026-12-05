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
        lock.lock()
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

    /// Signed out: forget the counts and what was seen.
    func clear() {
        update { $0 = .empty }
        defaults.removeObject(forKey: Self.recentsSeenKey)
    }
}
