import Foundation

/// Whether a call's media is encrypted, as the call screen, its one-time
/// notice and the connection sheet show it.
///
/// Aria calls are secure by default. A call whose media is not encrypted is
/// acceptable only when the user is told, so `.unencrypted` always shows: an
/// amber open lock on the call screen for the whole call, a notice once per
/// call, and "None (unencrypted)" in the connection sheet.
enum CallEncryption: Equatable {
    /// Not connected yet, or the core has not said: nothing is shown.
    case unknown
    case encrypted
    case unencrypted

    /// `isEncrypted` is the core's answer for the call, nil when it has none.
    /// Before a call connects nothing has been negotiated, so it is unknown
    /// whatever the core says.
    init(isConnected: Bool, isEncrypted: Bool?) {
        guard isConnected, let isEncrypted else {
            self = .unknown
            return
        }
        self = isEncrypted ? .encrypted : .unencrypted
    }

    /// The call's encryption as its last event left it.
    init(_ call: ActiveCall) {
        self.init(isConnected: call.isConnected, isEncrypted: call.isEncrypted)
    }

    /// What a call-state event says about encryption, for
    /// `ActiveCall.isEncrypted`: `CallInfo.encrypted` once the call is
    /// connected (the core sets it on `Connected`, carries it on every later
    /// event, and re-sends the call with the same state when it changes, as
    /// when a media re-offer after a network change drops the crypto). Nil
    /// for other states: before `Connected` the core says false because
    /// nothing has been negotiated, which is not "unencrypted".
    static func reported(state: CallState, encrypted: Bool) -> Bool? {
        switch state {
        case .connected, .onHold: return encrypted
        default: return nil
        }
    }

    /// "This call isn't encrypted…": the notice, the capsule's explanation
    /// and the spoken announcement.
    static var unencryptedExplanation: String {
        String(localized: "This call isn't encrypted. The phone system didn't accept a secure connection.")
    }
}

/// Which calls have had the "not encrypted" notice, so each call gets it
/// once: when it connects unencrypted, or the first time it drops to
/// unencrypted later. Kept outside the call screen so closing and reopening
/// the screen does not repeat it.
@MainActor
final class CallEncryptionNotices {
    static let shared = CallEncryptionNotices()

    private var notified: Set<UUID> = []

    /// Whether to show the notice for `call` now that it is `encryption`.
    /// True at most once per call.
    func shouldNotify(call: UUID, encryption: CallEncryption) -> Bool {
        guard encryption == .unencrypted else { return false }
        return notified.insert(call).inserted
    }

    /// Forget calls that have ended.
    func retain(only live: Set<UUID>) {
        notified.formIntersection(live)
    }
}

// MARK: - Require encryption

/// "Require encryption": the account setting that makes plain media a
/// failure instead of a fallback, as the desktop's `sdes-required` does
/// (aria #120). Off by default, as on the desktop.
///
/// The core offers SRTP and falls back to plain RTP when the far side
/// declines (`CallInfo.encrypted` says which happened). With this on the app
/// refuses that fallback:
/// - an incoming offer without a usable SRTP line is rejected before it is
///   answered;
/// - a call that connects, or later renegotiates, with `encrypted == false`
///   is ended at once with a notice saying why.
///
/// Outgoing calls: the answer's SDP is not exposed by the core, so there is no
/// check before media starts; the call is ended as soon as the core reports it
/// connected without SRTP, the same as an incoming one. Checking the answer
/// first needs the core to hand the app the answer SDP (or refuse plain media
/// itself).
///
/// What it cannot do: the core connects the media before it reports
/// `Connected`, so the first plain packets can be sent in the moment between
/// the connect and the app ending the call. Closing that fully needs the
/// engine to refuse plain media itself (a core option, not built).
enum EncryptionPolicy {
    static let defaultsKey = "requireEncryption"

    static func isRequired(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }

    static func setRequired(_ on: Bool, _ defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: defaultsKey)
    }

    /// Whether a connected call breaks the requirement. Only a call the core
    /// has actually reported on (`.connected` or `.onHold`) can.
    static func violates(required: Bool, state: CallState, encrypted: Bool) -> Bool {
        required && CallEncryption.reported(state: state, encrypted: encrypted) == false
    }

    /// Whether an SDP offer can be answered with SRTP: an audio section on
    /// `RTP/SAVP` with a crypto line for `AES_CM_128_HMAC_SHA1_80`, the one
    /// suite the core implements. Anything else would be answered in plain
    /// RTP.
    static func offerCanBeEncrypted(sdp: String) -> Bool {
        var audioIsSecure = false
        var inAudio = false
        var hasSuite = false
        for rawLine in sdp.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("m=") {
                inAudio = line.hasPrefix("m=audio")
                if inAudio { audioIsSecure = line.contains("RTP/SAVP") }
            } else if inAudio, line.hasPrefix("a=crypto:"), line.contains("AES_CM_128_HMAC_SHA1_80") {
                hasSuite = true
            }
        }
        return audioIsSecure && hasSuite
    }

    static var endedMessage: String {
        String(localized: "Call ended. It couldn't be encrypted, and Require Encryption is on.")
    }
}

/// The notice for a call ended by `EncryptionPolicy`.
struct EncryptionRefusedNotice: Identifiable, Equatable {
    let id = UUID()
    var message: String { EncryptionPolicy.endedMessage }
}
