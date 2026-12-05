import AriaKit
import Foundation
@testable import AriaWatch

/// A `WatchPBX` answering from canned values. Later tasks add their calls.
final class FakeWatchPBX: WatchPBX {
    var recents: Result<[PbxApiClient.ServerCall], Error> = .success([])
    private(set) var recentLimits: [Int] = []
    private(set) var signOuts = 0

    var deviceList: Result<[UserDevice], Error> = .success([])
    private(set) var deviceFetches = 0
    var placeResult: Result<String, Error> = .success("call-1")
    /// Answered in order; the last one repeats.
    var statuses: [Result<PbxApiClient.OriginatedCallStatus, Error>] = []
    private(set) var placed: [(destination: String, deviceId: String)] = []
    private(set) var statusAsks: [String] = []
    /// Runs as `placeCall` is asked, before it answers.
    var onPlaceCall: (() -> Void)?

    func signOut() async { signOuts += 1 }

    func recentCalls(limit: Int) async throws -> [PbxApiClient.ServerCall] {
        recentLimits.append(limit)
        return try recents.get()
    }

    func devices() async throws -> [UserDevice] {
        deviceFetches += 1
        return try deviceList.get()
    }

    func placeCall(destination: String, deviceId: String) async throws -> String {
        placed.append((destination, deviceId))
        onPlaceCall?()
        return try placeResult.get()
    }

    func callStatus(callId: String) async throws -> PbxApiClient.OriginatedCallStatus {
        let index = statusAsks.count
        statusAsks.append(callId)
        guard !statuses.isEmpty else { throw URLError(.timedOut) }
        return try statuses[min(index, statuses.count - 1)].get()
    }

    /// nil: no voicemail box.
    var voicemail: Result<[PbxApiClient.VoicemailMessage]?, Error> = .success([])
    var markReadResult: Result<Void, Error> = .success(())
    var deleteResult: Result<Void, Error> = .success(())
    private(set) var markedRead: [String] = []
    private(set) var deleted: [String] = []

    func voicemailMessages() async throws -> [PbxApiClient.VoicemailMessage]? { try voicemail.get() }

    func markVoicemailRead(id: String) async throws {
        markedRead.append(id)
        try markReadResult.get()
    }

    func deleteVoicemail(id: String) async throws {
        deleted.append(id)
        try deleteResult.get()
    }

    func downloadVoicemailAudio(id: String) async throws -> URL { URL(fileURLWithPath: "/tmp/\(id).m4a") }
}
