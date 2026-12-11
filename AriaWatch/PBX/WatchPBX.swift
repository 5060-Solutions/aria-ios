import AriaKit
import Foundation
import os

/// What the watch's screens ask of the PBX. Grows with each feature; tests
/// use fakes.
protocol WatchPBX: AnyObject {
    /// Unregister the watch's device (best effort), tell the iPhone, and
    /// forget the account.
    func signOut() async
    /// The newest call records of the signed-in extension, newest first.
    func recentCalls(limit: Int) async throws -> [PbxApiClient.ServerCall]
    /// The user's registered devices (`GET /me/devices`), in the PBX's order.
    /// The watch has no SIP registration, so none of them is the watch.
    func devices() async throws -> [UserDevice]
    /// Ring `deviceId` and have it dial `destination` (`POST /me/calls`): the call id.
    func placeCall(destination: String, deviceId: String) async throws -> String
    /// How a call from `placeCall` is going.
    func callStatus(callId: String) async throws -> PbxApiClient.OriginatedCallStatus

    /// The extension's voicemail, newest first as the PBX lists it; nil when
    /// the extension has no voicemail box.
    func voicemailMessages() async throws -> [PbxApiClient.VoicemailMessage]?
    func markVoicemailRead(id: String) async throws
    func deleteVoicemail(id: String) async throws
    /// The message's audio in a temporary file the caller deletes.
    func downloadVoicemailAudio(id: String) async throws -> URL

    /// The extension's Do Not Disturb (`GET /extensions/{id}/features`).
    func features() async throws -> PbxApiClient.ExtensionFeatures
    func setDoNotDisturb(_ enabled: Bool) async throws
    /// The extension's call forwards: at most one of each type.
    func forwards() async throws -> [PbxApiClient.CallForward]
    func createForward(type: PbxApiClient.ForwardType, destination: String, ringTimeoutSecs: Int,
                       enabled: Bool) async throws -> PbxApiClient.CallForward
    func updateForward(id: String, destination: String, ringTimeoutSecs: Int,
                       enabled: Bool) async throws -> PbxApiClient.CallForward

    /// The inboxes (numbers that text) this extension may use; empty when it has none.
    func inboxes() async throws -> [PbxApiClient.MessagingInbox]
    func conversations(didId: String) async throws -> [PbxApiClient.MessagingConversation]
    /// The last 20 messages with `number`, as the PBX sends them.
    func thread(didId: String, number: String) async throws -> PbxApiClient.MessagingThread
    /// A retry that reuses `idempotencyKey` does not send twice.
    func send(didId: String, to: String, body: String, idempotencyKey: String) async throws

    /// The extension's internal chat conversations, newest first. Throws
    /// `ChatUnavailable` when the PBX has no such route yet.
    func chatConversations() async throws -> [PbxApiClient.ChatConversation]
    /// The last `limit` messages with `peerId`, newest first as the PBX sends them.
    func chatMessages(peerId: String, limit: Int) async throws -> [PbxApiClient.ChatMessage]
    /// `clientMessageId` makes a retry safe: the PBX answers a repeat with the original message.
    func sendChat(peerId: String, body: String, clientMessageId: String) async throws -> PbxApiClient.ChatMessage
    func markChatRead(id: String) async throws

    /// The company directory, conditional on the ETag held (`GET /me/directory`).
    func directory(ifNoneMatch: String?) async throws -> DirectoryFetch
    /// A directory photo at `size`, conditional on the ETag held.
    func directoryPhoto(path: String, size: DirectoryPhotoSize, ifNoneMatch: String?) async throws -> DirectoryPhotoFetch
}

/// `WatchPBX` over the watch's own REST session.
final class LiveWatchPBX: WatchPBX {
    private let store: WatchAccountStore
    private let session: PbxSession
    private let client: () -> PbxApiClient?
    private let send: ([String: Any]) -> Void
    /// The voicemail box of one extension, found once per pairing. Locked:
    /// the background glance refresh and the screens both ask for it.
    private let cachedBox = OSAllocatedUnfairLock<CachedBox?>(initialState: nil)

    private struct CachedBox: Sendable {
        let generation: Int64?
        let extensionId: String
        let boxId: String
    }

    init(store: WatchAccountStore, session: PbxSession, client: @escaping () -> PbxApiClient?,
         send: @escaping ([String: Any]) -> Void = { PhoneLink.shared.send($0) }) {
        self.store = store
        self.session = session
        self.client = client
        self.send = send
    }

    private func apiClient() throws -> PbxApiClient {
        guard let api = client() else { throw PbxSessionError.notSignedIn }
        return api
    }

    /// The client and the ids login records. Missing with an account held:
    /// log in again, which records them (a refusal means "Set up again"),
    /// rather than fail with the account still on screen.
    private func signedIn() async throws -> (api: PbxApiClient, extensionId: String, tenantId: String) {
        let api = try apiClient()
        if store.extensionId == nil || store.tenantId == nil {
            _ = try await WatchSignIn.relogin(store: store, api: api, send: send)
        }
        guard let extensionId = store.extensionId, let tenantId = store.tenantId else {
            throw PbxSessionError.notSignedIn
        }
        return (api, extensionId, tenantId)
    }

    /// Runs `operation` with a JWT, but only while the account the operation
    /// started under is still held. A 401 retry logs in with the account held
    /// now; after an account switch that would send the new account's JWT to
    /// the old account's server, so it throws `notSignedIn` instead.
    private func authorized<T>(_ generation: Int64?,
                               _ operation: @escaping (String) async throws -> T) async throws -> T {
        try await session.authorized { jwt in
            guard store.heldGeneration == generation else { throw PbxSessionError.notSignedIn }
            return try await operation(jwt)
        }
    }

    func recentCalls(limit: Int) async throws -> [PbxApiClient.ServerCall] {
        let generation = store.heldGeneration
        let (api, extensionId, _) = try await signedIn()
        return try await authorized(generation) { jwt in
            try await api.callRecords(jwt: jwt, extensionId: extensionId, limit: limit)
        }
    }

    func devices() async throws -> [UserDevice] {
        let generation = store.heldGeneration
        let api = try apiClient()
        return try await authorized(generation) { jwt in try await api.userDevices(jwt: jwt) }
    }

    func placeCall(destination: String, deviceId: String) async throws -> String {
        let generation = store.heldGeneration
        let api = try apiClient()
        return try await authorized(generation) { jwt in
            try await api.placeCall(jwt: jwt, destination: destination, deviceId: deviceId)
        }
    }

    func callStatus(callId: String) async throws -> PbxApiClient.OriginatedCallStatus {
        let generation = store.heldGeneration
        let (api, _, tenantId) = try await signedIn()
        return try await authorized(generation) { jwt in
            try await api.originatedCallStatus(jwt: jwt, tenantId: tenantId, callId: callId)
        }
    }

    func voicemailMessages() async throws -> [PbxApiClient.VoicemailMessage]? {
        let generation = store.heldGeneration
        let (api, extensionId, _) = try await signedIn()
        let boxId: String
        if let cached = cachedBox.withLock({ $0 }), cached.generation == generation,
           cached.extensionId == extensionId {
            boxId = cached.boxId
        } else {
            let box = try await authorized(generation) { jwt in
                try await api.voicemailBox(jwt: jwt, extensionId: extensionId)
            }
            guard let box else { return nil }
            cachedBox.withLock { $0 = CachedBox(generation: generation, extensionId: extensionId, boxId: box.id) }
            boxId = box.id
        }
        return try await authorized(generation) { jwt in
            try await api.voicemailMessages(jwt: jwt, boxId: boxId)
        }
    }

    func markVoicemailRead(id: String) async throws {
        let generation = store.heldGeneration
        let api = try apiClient()
        try await authorized(generation) { jwt in try await api.markVoicemailRead(jwt: jwt, messageId: id) }
    }

    func deleteVoicemail(id: String) async throws {
        let generation = store.heldGeneration
        let api = try apiClient()
        try await authorized(generation) { jwt in try await api.deleteVoicemail(jwt: jwt, messageId: id) }
    }

    func downloadVoicemailAudio(id: String) async throws -> URL {
        let generation = store.heldGeneration
        let api = try apiClient()
        return try await authorized(generation) { jwt in
            try await api.downloadVoicemailAudio(jwt: jwt, messageId: id)
        }
    }

    func features() async throws -> PbxApiClient.ExtensionFeatures {
        let generation = store.heldGeneration
        let (api, extensionId, _) = try await signedIn()
        return try await authorized(generation) { jwt in try await api.features(jwt: jwt, extensionId: extensionId) }
    }

    func setDoNotDisturb(_ enabled: Bool) async throws {
        let generation = store.heldGeneration
        let (api, extensionId, _) = try await signedIn()
        try await authorized(generation) { jwt in
            try await api.setDoNotDisturb(jwt: jwt, extensionId: extensionId, enabled: enabled)
        }
    }

    func forwards() async throws -> [PbxApiClient.CallForward] {
        let generation = store.heldGeneration
        let (api, extensionId, _) = try await signedIn()
        return try await authorized(generation) { jwt in try await api.forwards(jwt: jwt, extensionId: extensionId) }
    }

    func createForward(type: PbxApiClient.ForwardType, destination: String, ringTimeoutSecs: Int,
                       enabled: Bool) async throws -> PbxApiClient.CallForward {
        let generation = store.heldGeneration
        let (api, extensionId, _) = try await signedIn()
        return try await authorized(generation) { jwt in
            try await api.createForward(jwt: jwt, extensionId: extensionId, type: type, destination: destination,
                                        ringTimeoutSecs: ringTimeoutSecs, enabled: enabled)
        }
    }

    func updateForward(id: String, destination: String, ringTimeoutSecs: Int,
                       enabled: Bool) async throws -> PbxApiClient.CallForward {
        let generation = store.heldGeneration
        let api = try apiClient()
        return try await authorized(generation) { jwt in
            try await api.updateForward(jwt: jwt, id: id, destination: destination,
                                        ringTimeoutSecs: ringTimeoutSecs, enabled: enabled)
        }
    }

    func inboxes() async throws -> [PbxApiClient.MessagingInbox] {
        let generation = store.heldGeneration
        let (api, _, tenantId) = try await signedIn()
        return try await authorized(generation) { jwt in try await api.messagingInboxes(jwt: jwt, tenantId: tenantId) }
    }

    func conversations(didId: String) async throws -> [PbxApiClient.MessagingConversation] {
        let generation = store.heldGeneration
        let (api, _, tenantId) = try await signedIn()
        return try await authorized(generation) { jwt in
            try await api.messagingConversations(jwt: jwt, tenantId: tenantId, didId: didId, limit: 50)
        }
    }

    func thread(didId: String, number: String) async throws -> PbxApiClient.MessagingThread {
        let generation = store.heldGeneration
        let (api, _, tenantId) = try await signedIn()
        return try await authorized(generation) { jwt in
            try await api.messagingThread(jwt: jwt, tenantId: tenantId, didId: didId, number: number,
                                          limit: MessagesModel.threadLimit)
        }
    }

    func send(didId: String, to: String, body: String, idempotencyKey: String) async throws {
        let generation = store.heldGeneration
        let (api, _, tenantId) = try await signedIn()
        _ = try await authorized(generation) { jwt in
            try await api.sendMessage(jwt: jwt, tenantId: tenantId, didId: didId, to: to, body: body,
                                      attachmentIds: [], idempotencyKey: idempotencyKey)
        }
    }

    func chatConversations() async throws -> [PbxApiClient.ChatConversation] {
        let generation = store.heldGeneration
        let (api, extensionId, _) = try await signedIn()
        return try await authorized(generation) { jwt in
            try await api.chatConversations(jwt: jwt, extensionId: extensionId, limit: 50)
        }
    }

    func chatMessages(peerId: String, limit: Int) async throws -> [PbxApiClient.ChatMessage] {
        let generation = store.heldGeneration
        let (api, extensionId, _) = try await signedIn()
        return try await authorized(generation) { jwt in
            try await api.chatMessages(jwt: jwt, extensionId: extensionId, peerId: peerId, limit: limit)
        }
    }

    func sendChat(peerId: String, body: String, clientMessageId: String) async throws -> PbxApiClient.ChatMessage {
        let generation = store.heldGeneration
        let (api, extensionId, tenantId) = try await signedIn()
        return try await authorized(generation) { jwt in
            try await api.sendChatMessage(jwt: jwt, extensionId: extensionId, tenantId: tenantId,
                                          toExtensionId: peerId, body: body, clientMessageId: clientMessageId)
        }
    }

    func markChatRead(id: String) async throws {
        let generation = store.heldGeneration
        let api = try apiClient()
        try await authorized(generation) { jwt in try await api.markChatMessageRead(jwt: jwt, id: id) }
    }

    func directory(ifNoneMatch: String?) async throws -> DirectoryFetch {
        let generation = store.heldGeneration
        let api = try apiClient()
        return try await authorized(generation) { jwt in
            try await api.directory(jwt: jwt, ifNoneMatch: ifNoneMatch)
        }
    }

    func directoryPhoto(path: String, size: DirectoryPhotoSize, ifNoneMatch: String?) async throws -> DirectoryPhotoFetch {
        let generation = store.heldGeneration
        let api = try apiClient()
        return try await authorized(generation) { jwt in
            try await api.directoryPhoto(jwt: jwt, path: path, size: size, ifNoneMatch: ifNoneMatch)
        }
    }

    func signOut() async {
        cachedBox.withLock { $0 = nil }
        if let deviceId = store.pbxDeviceId, let api = client() {
            // 204 and 404 are done. Anything else is not retried from here: the
            // account is wiped below, so the phone (told `signed_out`) removes
            // the device it knows.
            _ = try? await session.authorized { jwt in
                try await api.unregisterDevice(jwt: jwt, deviceId: deviceId)
            }
        }
        if let generation = store.heldGeneration {
            if let message = try? WatchPairingState(generation: generation, paired: false).signedOutMessage() {
                send(message)
            }
            store.lastUnpairedGeneration = max(store.lastUnpairedGeneration, generation)
        }
        store.wipe()
    }
}

/// The app's single store, session and PBX.
enum WatchServices {
    static let store = WatchAccountStore()
    static let client: (String) -> PbxApiClient = { PbxApiClient(baseUrl: $0) }
    static let session = makeWatchSession(store: store, client: client)
    static let pbx = LiveWatchPBX(store: store, session: session, client: {
        store.account.map { client($0.apiUrl) }
    })
}
