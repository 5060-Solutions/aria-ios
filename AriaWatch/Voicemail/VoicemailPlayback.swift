import AriaKit
import Foundation
import Observation

/// Downloads one voicemail on demand and plays it. The download is a stored
/// task, so `close()` cancels it and a file that arrives late is deleted
/// instead of played.
@MainActor @Observable
final class VoicemailPlayback {
    private(set) var downloading = false
    private(set) var failed = false

    let player: any VoicemailPlaying
    private let download: @MainActor () async throws -> URL
    private let sessionEnded: @MainActor () -> Void
    private var audioURL: URL?
    private var task: Task<Void, Never>?

    init(
        player: any VoicemailPlaying,
        download: @escaping @MainActor () async throws -> URL,
        sessionEnded: @escaping @MainActor () -> Void
    ) {
        self.player = player
        self.download = download
        self.sessionEnded = sessionEnded
    }

    var isPlaying: Bool { player.isPlaying }

    func toggle() {
        failed = false
        if player.isPlaying {
            player.pause()
            return
        }
        guard !downloading else { return }
        if let audioURL {
            play(audioURL)
            return
        }
        downloading = true
        task = Task { await fetchAndPlay() }
    }

    /// Stop playback, cancel a running download and delete the file.
    func close() {
        task?.cancel()
        task = nil
        downloading = false
        player.stop()
        if let audioURL { try? FileManager.default.removeItem(at: audioURL) }
        audioURL = nil
    }

    private func fetchAndPlay() async {
        defer {
            if !Task.isCancelled { downloading = false }
        }
        do {
            let url = try await download()
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: url)
                return
            }
            audioURL = url
            play(url)
        } catch {
            guard !Task.isCancelled else { return }
            if case PbxSessionError.notSignedIn = error { sessionEnded() }
            failed = true
        }
    }

    private func play(_ url: URL) {
        do {
            try player.play(url)
        } catch {
            failed = true
        }
    }
}
