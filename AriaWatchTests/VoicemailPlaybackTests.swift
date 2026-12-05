import Foundation
import XCTest
@testable import AriaWatch

@MainActor
private final class FakePlayer: VoicemailPlaying {
    var isPlaying = false
    private(set) var played: [URL] = []
    private(set) var stops = 0
    func play(_ url: URL) throws { played.append(url); isPlaying = true }
    func pause() { isPlaying = false }
    func stop() { stops += 1; isPlaying = false }
}

@MainActor
final class VoicemailPlaybackTests: XCTestCase {
    private var continuation: CheckedContinuation<URL, Error>?

    private func tempFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vm-\(UUID().uuidString).wav")
        try Data([1]).write(to: url)
        return url
    }

    private func makePlayback(_ player: FakePlayer) -> VoicemailPlayback {
        VoicemailPlayback(
            player: player,
            download: { [unowned self] in
                try await withCheckedThrowingContinuation { continuation = $0 }
            },
            sessionEnded: {})
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    func testCloseDuringDownloadDeletesTheFileAndNeverPlays() async throws {
        let player = FakePlayer()
        let playback = makePlayback(player)
        playback.toggle()
        await settle()
        XCTAssertTrue(playback.downloading)
        playback.close()
        let file = try tempFile()
        continuation?.resume(returning: file)
        await settle()
        XCTAssertTrue(player.played.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(playback.downloading)
    }

    func testDownloadThenPlayThenCloseRemovesFile() async throws {
        let player = FakePlayer()
        let playback = makePlayback(player)
        playback.toggle()
        await settle()
        let file = try tempFile()
        continuation?.resume(returning: file)
        await settle()
        XCTAssertEqual(player.played, [file])
        XCTAssertTrue(playback.isPlaying)
        playback.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(player.isPlaying)
    }

    func testDownloadFailureSetsFailed() async {
        let player = FakePlayer()
        let playback = makePlayback(player)
        playback.toggle()
        await settle()
        continuation?.resume(throwing: URLError(.notConnectedToInternet))
        await settle()
        XCTAssertTrue(playback.failed)
        XCTAssertFalse(playback.downloading)
    }
}
