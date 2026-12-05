import AVFoundation
import Foundation
import Observation

@MainActor
protocol VoicemailPlaying: AnyObject {
    func play(_ url: URL) throws
    func pause()
    func stop()
    var isPlaying: Bool { get }
}

/// Plays one voicemail file with `AVAudioPlayer` on the playback audio
/// session. The session is active only while a message plays or is paused.
@MainActor @Observable
final class VoicemailPlayer: NSObject, VoicemailPlaying, AVAudioPlayerDelegate {
    private(set) var isPlaying = false
    private var player: AVAudioPlayer?
    private var loaded: URL?

    func play(_ url: URL) throws {
        if let player, loaded == url {
            player.play()
            isPlaying = true
            return
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, policy: .default)
        try session.setActive(true)
        let next = try AVAudioPlayer(contentsOf: url)
        next.delegate = self
        guard next.play() else {
            deactivate()
            throw CocoaError(.fileReadCorruptFile)
        }
        player = next
        loaded = url
        isPlaying = true
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func stop() {
        player?.stop()
        player = nil
        loaded = nil
        isPlaying = false
        deactivate()
    }

    private func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}
