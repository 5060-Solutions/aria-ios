import Foundation
import SwiftUI

/// The recording consent tone: a short beep the other party hears when a
/// recording starts, so they know the call is recorded. Same sound and
/// settings as the desktop's (aria #124). Off by default, like the desktop.
///
/// The core mixes the tone into the audio it sends (and records), so the far
/// end hears it and so does the recording, even while muted; it is not played
/// on this phone's speaker. Needs aria-mobile-core's
/// `start_recording_with_consent_tone`.
struct RecordingTone: Equatable {
    static let enabledKey = "recordingToneEnabled"
    static let repeatKey = "recordingToneRepeatSecs"

    /// How often the tone repeats while recording.
    enum Repeat: Int, CaseIterable, Identifiable {
        case once = 0
        case every15 = 15
        case every30 = 30
        case every60 = 60

        var id: Int { rawValue }

        var title: LocalizedStringKey {
            switch self {
            case .once: return "Once"
            case .every15: return "Every 15 seconds"
            case .every30: return "Every 30 seconds"
            case .every60: return "Every minute"
            }
        }
    }

    var repeats: Repeat

    /// What the core takes: 0 plays it once.
    var repeatSecs: UInt32 { UInt32(repeats.rawValue) }

    /// The tone to play for a recording that starts now, or nil when the
    /// setting is off.
    static func current(_ defaults: UserDefaults = .standard) -> RecordingTone? {
        guard defaults.bool(forKey: enabledKey) else { return nil }
        return RecordingTone(repeats: Repeat(rawValue: defaults.integer(forKey: repeatKey)) ?? .once)
    }
}
