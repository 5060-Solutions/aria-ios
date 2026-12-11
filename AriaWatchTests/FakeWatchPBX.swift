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

    /// Runs as `recentCalls` is asked, before it answers.
    var onRecents: (() -> Void)?

    func recentCalls(limit: Int) async throws -> [PbxApiClient.ServerCall] {
        recentLimits.append(limit)
        onRecents?()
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

    /// Runs as `voicemailMessages` is asked, before it answers.
    var onVoicemail: (() -> Void)?

    func voicemailMessages() async throws -> [PbxApiClient.VoicemailMessage]? {
        onVoicemail?()
        return try voicemail.get()
    }

    func markVoicemailRead(id: String) async throws {
        markedRead.append(id)
        try markReadResult.get()
    }

    func deleteVoicemail(id: String) async throws {
        deleted.append(id)
        try deleteResult.get()
    }

    func downloadVoicemailAudio(id: String) async throws -> URL { URL(fileURLWithPath: "/tmp/\(id).m4a") }

    /// The extension's Do Not Disturb as `features()` answers.
    var dndState: Result<Bool, Error> = .success(false)
    var dndResult: Result<Void, Error> = .success(())
    /// Every `setDoNotDisturb` asked.
    private(set) var dnd: [Bool] = []
    var forwardList: Result<[PbxApiClient.CallForward], Error> = .success([])
    /// Answers `createForward` and `updateForward` when it is a failure.
    var forwardResult: Result<Void, Error> = .success(())

    enum ForwardCall: Equatable {
        case create(type: PbxApiClient.ForwardType, destination: String, ringTimeoutSecs: Int, enabled: Bool)
        case update(id: String, destination: String, ringTimeoutSecs: Int, enabled: Bool)
    }
    private(set) var forwardCalls: [ForwardCall] = []

    func features() async throws -> PbxApiClient.ExtensionFeatures {
        PbxApiClient.ExtensionFeatures(doNotDisturb: try dndState.get())
    }

    func setDoNotDisturb(_ enabled: Bool) async throws {
        dnd.append(enabled)
        try dndResult.get()
    }

    func forwards() async throws -> [PbxApiClient.CallForward] { try forwardList.get() }

    func createForward(type: PbxApiClient.ForwardType, destination: String, ringTimeoutSecs: Int,
                       enabled: Bool) async throws -> PbxApiClient.CallForward {
        forwardCalls.append(.create(type: type, destination: destination, ringTimeoutSecs: ringTimeoutSecs, enabled: enabled))
        try forwardResult.get()
        return PbxApiClient.CallForward(id: "new-\(type.rawValue)", forwardType: type, destination: destination,
                                        ringTimeoutSecs: ringTimeoutSecs, enabled: enabled)
    }

    func updateForward(id: String, destination: String, ringTimeoutSecs: Int,
                       enabled: Bool) async throws -> PbxApiClient.CallForward {
        forwardCalls.append(.update(id: id, destination: destination, ringTimeoutSecs: ringTimeoutSecs, enabled: enabled))
        try forwardResult.get()
        let type = (try? forwardList.get())?.first { $0.id == id }?.forwardType ?? .unconditional
        return PbxApiClient.CallForward(id: id, forwardType: type, destination: destination,
                                        ringTimeoutSecs: ringTimeoutSecs, enabled: enabled)
    }

    var inboxList: Result<[PbxApiClient.MessagingInbox], Error> = .success([])
    /// Conversations by inbox id.
    var conversationLists: [String: [PbxApiClient.MessagingConversation]] = [:]
    /// Inboxes whose conversations fail to load.
    var conversationFailures: [String: Error] = [:]
    var threadResult: Result<PbxApiClient.MessagingThread, Error> = .success(
        PbxApiClient.MessagingThread(remoteNumber: "", optedOut: false, messages: []))
    private(set) var threadAsks: [(didId: String, number: String)] = []
    /// Answered in order; the last one repeats. Empty: every send succeeds.
    var sendResults: [Result<Void, Error>] = []
    private(set) var sent: [(didId: String, to: String, body: String, key: String)] = []

    func inboxes() async throws -> [PbxApiClient.MessagingInbox] { try inboxList.get() }

    func conversations(didId: String) async throws -> [PbxApiClient.MessagingConversation] {
        if let failure = conversationFailures[didId] { throw failure }
        return conversationLists[didId] ?? []
    }

    func thread(didId: String, number: String) async throws -> PbxApiClient.MessagingThread {
        threadAsks.append((didId, number))
        return try threadResult.get()
    }

    func send(didId: String, to: String, body: String, idempotencyKey: String) async throws {
        let index = sent.count
        sent.append((didId, to, body, idempotencyKey))
        guard !sendResults.isEmpty else { return }
        try sendResults[min(index, sendResults.count - 1)].get()
    }

    var chatList: Result<[PbxApiClient.ChatConversation], Error> = .success([])
    /// Newest first, as the PBX sends them.
    var chatThread: Result<[PbxApiClient.ChatMessage], Error> = .success([])
    var chatSendResult: Result<Void, Error> = .success(())
    /// Message ids whose mark-read fails.
    var chatReadFailures: Set<String> = []
    private(set) var chatListAsks = 0
    private(set) var chatThreadAsks: [(peerId: String, limit: Int)] = []
    private(set) var chatSent: [(peerId: String, body: String, clientMessageId: String)] = []
    /// The id the PBX answers a send with, when set (a repeat answers the original).
    var chatSentMessageId: String?
    private(set) var chatMarkedRead: [String] = []
    /// Runs as `chatConversations` is asked, before it answers.
    var onChatList: (() -> Void)?
    /// Runs as `chatMessages` is asked, before it answers.
    var onChatThread: (() -> Void)?

    func chatConversations() async throws -> [PbxApiClient.ChatConversation] {
        chatListAsks += 1
        onChatList?()
        return try chatList.get()
    }

    func chatMessages(peerId: String, limit: Int) async throws -> [PbxApiClient.ChatMessage] {
        chatThreadAsks.append((peerId, limit))
        onChatThread?()
        return try chatThread.get()
    }

    func sendChat(peerId: String, body: String, clientMessageId: String) async throws -> PbxApiClient.ChatMessage {
        chatSent.append((peerId, body, clientMessageId))
        try chatSendResult.get()
        return PbxApiClient.ChatMessage(id: chatSentMessageId ?? "sent-\(chatSent.count)", tenantId: "t1", fromExtensionId: "me",
                                        toExtensionId: peerId, body: body, isRead: true,
                                        createdAt: Date(timeIntervalSince1970: 1_800_000_900))
    }

    /// Thrown by every `markChatRead`, when set.
    var chatReadError: Error?
    /// Runs as `markChatRead` is asked, before it answers.
    var onChatRead: (() -> Void)?

    func markChatRead(id: String) async throws {
        chatMarkedRead.append(id)
        onChatRead?()
        if let chatReadError { throw chatReadError }
        if chatReadFailures.contains(id) { throw URLError(.timedOut) }
    }

    var directoryResults: [Result<DirectoryFetch, Error>] = []
    private(set) var directoryAsks: [String?] = []
    var photoResult: Result<DirectoryPhotoFetch, Error> = .success(.missing)
    private(set) var photoAsks: [(path: String, size: DirectoryPhotoSize)] = []

    func directory(ifNoneMatch: String?) async throws -> DirectoryFetch {
        directoryAsks.append(ifNoneMatch)
        guard !directoryResults.isEmpty else { return .notModified }
        return try directoryResults.removeFirst().get()
    }

    func directoryPhoto(path: String, size: DirectoryPhotoSize, ifNoneMatch: String?) async throws -> DirectoryPhotoFetch {
        photoAsks.append((path, size))
        return try photoResult.get()
    }
}
