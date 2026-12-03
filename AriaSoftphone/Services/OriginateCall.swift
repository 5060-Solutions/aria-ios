import Foundation

// The app's half of "place a call from the app": the PBX rings this phone
// with a marker (`originateId`, `originateTo`), the user taps to answer with
// an inactive answer, the gateway answers the PBX's REFER, and only then does
// this app place an ordinary outgoing call to the number.
//
// Nothing here dials from the push or the offer alone: the one signal to dial
// is the gateway's `originate_refer`, read with `fetchOriginateRefer`.

/// What the PBX asked this phone to call: a request id and a number.
struct OriginateTarget: Equatable {
    let id: String
    let to: String
}

enum OriginateMarkerRules {
    /// The marker a push (or offer) carries, or nil when it is not a
    /// well-formed one. Strict, as the gateway and the core are: the id is a
    /// hyphenated UUID, the destination an optional "+" and 1 to 32 ASCII
    /// digits. Nothing is cleaned up, so a marker that is off is an ordinary
    /// call.
    static func target(id: String?, to: String?) -> OriginateTarget? {
        guard let id, let to, isUUID(id), isDestination(to) else { return nil }
        return OriginateTarget(id: id, to: to)
    }

    static func isUUID(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return text.allSatisfy { $0 == "-" || ($0.isASCII && $0.isHexDigit) }
    }

    static func isDestination(_ text: String) -> Bool {
        let digits = text.hasPrefix("+") ? text.dropFirst() : Substring(text)
        return (1...32).contains(digits.count) && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// An id as the once-only store keeps it.
    static func key(_ id: String) -> String { id.lowercased() }
}

// MARK: - Once per id

/// The ids this phone has already placed a call for, kept across relaunches:
/// a request is dialed at most once, however often it is delivered.
final class OriginateOnceStore {
    static let shared = OriginateOnceStore()
    static let defaultsKey = "originate.claimedIds"

    private let defaults: UserDefaults
    private let limit: Int
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard, limit: Int = 200) {
        self.defaults = defaults
        self.limit = limit
    }

    /// Record `id` as used. True the first time, false for any repeat. The
    /// newest `limit` ids are kept.
    func claim(_ id: String) -> Bool {
        let key = OriginateMarkerRules.key(id)
        lock.lock()
        defer { lock.unlock() }
        var ids = defaults.stringArray(forKey: Self.defaultsKey) ?? []
        guard !ids.contains(key) else { return false }
        ids.append(key)
        if ids.count > limit { ids.removeFirst(ids.count - limit) }
        defaults.set(ids, forKey: Self.defaultsKey)
        return true
    }
}

// MARK: - Guards

enum OriginateGuard {
    /// The offer must repeat the push's marker exactly. A marker on only one
    /// of them, or two that differ, is refused; neither is a marker at all
    /// when both are nil (an ordinary call).
    static func offerMatches(pushed: OriginateTarget?, offered: OriginateTarget?) -> Bool {
        pushed == offered
    }

    /// Whether the number may be dialed now: not an emergency number (those
    /// are for the phone itself), and an id not used before. Claims the id
    /// only when it says yes.
    static func mayDial(_ target: OriginateTarget, store: OriginateOnceStore = .shared) -> Bool {
        guard !EmergencyDialer.isEmergency(target.to) else { return false }
        return store.claim(target.id)
    }
}

// MARK: - Polling

enum OriginateOutcome: Equatable {
    /// The gateway reported the refer and it is the one asked for.
    case dial(OriginateTarget)
    /// The refer is not the request's, or the core will not vouch for it.
    case refused
    /// The call ended without a refer, or none came in time.
    case failed
}

enum OriginatePoller {
    static let interval: TimeInterval = 0.5
    /// Elapsed time, not a count of polls.
    static let deadline: TimeInterval = 15

    /// Ask the gateway until it reports the refer, the call fails, or
    /// `deadline` seconds have gone by (by `now`, which counts the time the
    /// polls themselves take). `fetch` is `fetch_originate_refer`: nil is
    /// "not yet"; `InvalidState` means never dial; `CallFailed` means the call
    /// ended with no refer; any other error is transient.
    static func run(
        expected: OriginateTarget,
        fetch: () throws -> OriginateTarget?,
        now: () -> TimeInterval,
        sleep: (TimeInterval) -> Void
    ) -> OriginateOutcome {
        let start = now()
        while now() - start < deadline {
            do {
                if let refer = try fetch() {
                    return refer == expected ? .dial(refer) : .refused
                }
            } catch MobileError.InvalidState {
                return .refused
            } catch MobileError.CallFailed {
                return .failed
            } catch {
                // Transient: keep going until the deadline.
            }
            sleep(interval)
        }
        return .failed
    }
}

// MARK: - Words

extension OriginateLabel {
    /// What the system's call screen says while the phone rings for the call
    /// the user asked for: "Your call to <formatted number>".
    static func callKitName(to destination: String, name: String? = nil, country: String = DefaultCountry.cached) -> String {
        let target = name.flatMap { $0.isEmpty ? nil : $0 } ?? PhoneFormat(country: country).listed(destination)
        return String(localized: "Your call to \(target)")
    }

    /// The requesting side, when the chosen device is a phone running Aria.
    static var answerOnPhone: String { String(localized: "Answer on your phone to place the call") }

    /// The notice when the call could not be placed.
    static var couldNotPlace: String { String(localized: "Could not place the call") }
}

extension OriginateLabel {
    /// What the in-app call screen says while it rings: the user asked for
    /// this call, so one tap places it.
    static var answerPrompt: String { String(localized: "Answer to place your call") }
}
