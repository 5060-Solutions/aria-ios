import AriaKit
import Foundation

/// Where the person last chose to talk. Set only by a choice in the picker;
/// a long-press on Call reads it and never changes it.
protocol LastChoiceStore: AnyObject {
    var last: TalkOn? { get set }
}

/// `LastChoiceStore` in UserDefaults under "talkOn.last"; `WatchAccountStore.wipe()`
/// removes it with the account.
final class UserDefaultsLastChoiceStore: LastChoiceStore {
    static let key = "talkOn.last"
    private static let watchValue = "watch"
    private static let devicePrefix = "device:"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var last: TalkOn? {
        get {
            guard let raw = defaults.string(forKey: Self.key) else { return nil }
            if raw == Self.watchValue { return .watch }
            if raw.hasPrefix(Self.devicePrefix) {
                let id = String(raw.dropFirst(Self.devicePrefix.count))
                return id.isEmpty ? nil : .device(registrationId: id)
            }
            return nil
        }
        set {
            switch newValue {
            case nil: defaults.removeObject(forKey: Self.key)
            case .watch: defaults.set(Self.watchValue, forKey: Self.key)
            case .device(let id): defaults.set(Self.devicePrefix + id, forKey: Self.key)
            }
        }
    }
}
