import AriaKit
import Foundation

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
}

/// `WatchPBX` over the watch's own REST session.
final class LiveWatchPBX: WatchPBX {
    private let store: WatchAccountStore
    private let session: PbxSession
    private let client: () -> PbxApiClient?
    private let send: ([String: Any]) -> Void
    /// The voicemail box of one extension, found once per account.
    private var cachedBox: (extensionId: String, boxId: String)?

    init(store: WatchAccountStore, session: PbxSession, client: @escaping () -> PbxApiClient?,
         send: @escaping ([String: Any]) -> Void = { PhoneLink.shared.send($0) }) {
        self.store = store
        self.session = session
        self.client = client
        self.send = send
    }

    func recentCalls(limit: Int) async throws -> [PbxApiClient.ServerCall] {
        guard let api = client(), let extensionId = store.extensionId else {
            throw PbxSessionError.notSignedIn
        }
        return try await session.authorized { jwt in
            try await api.callRecords(jwt: jwt, extensionId: extensionId, limit: limit)
        }
    }

    func devices() async throws -> [UserDevice] {
        guard let api = client() else { throw PbxSessionError.notSignedIn }
        return try await session.authorized { jwt in try await api.userDevices(jwt: jwt) }
    }

    func placeCall(destination: String, deviceId: String) async throws -> String {
        guard let api = client() else { throw PbxSessionError.notSignedIn }
        return try await session.authorized { jwt in
            try await api.placeCall(jwt: jwt, destination: destination, deviceId: deviceId)
        }
    }

    func callStatus(callId: String) async throws -> PbxApiClient.OriginatedCallStatus {
        guard let api = client(), let tenantId = store.tenantId else { throw PbxSessionError.notSignedIn }
        return try await session.authorized { jwt in
            try await api.originatedCallStatus(jwt: jwt, tenantId: tenantId, callId: callId)
        }
    }

    func voicemailMessages() async throws -> [PbxApiClient.VoicemailMessage]? {
        guard let api = client(), let extensionId = store.extensionId else {
            throw PbxSessionError.notSignedIn
        }
        let boxId: String
        if let cached = cachedBox, cached.extensionId == extensionId {
            boxId = cached.boxId
        } else {
            let box = try await session.authorized { jwt in
                try await api.voicemailBox(jwt: jwt, extensionId: extensionId)
            }
            guard let box else { return nil }
            cachedBox = (extensionId, box.id)
            boxId = box.id
        }
        return try await session.authorized { jwt in
            try await api.voicemailMessages(jwt: jwt, boxId: boxId)
        }
    }

    func markVoicemailRead(id: String) async throws {
        guard let api = client() else { throw PbxSessionError.notSignedIn }
        try await session.authorized { jwt in try await api.markVoicemailRead(jwt: jwt, messageId: id) }
    }

    func deleteVoicemail(id: String) async throws {
        guard let api = client() else { throw PbxSessionError.notSignedIn }
        try await session.authorized { jwt in try await api.deleteVoicemail(jwt: jwt, messageId: id) }
    }

    func downloadVoicemailAudio(id: String) async throws -> URL {
        guard let api = client() else { throw PbxSessionError.notSignedIn }
        return try await session.authorized { jwt in
            try await api.downloadVoicemailAudio(jwt: jwt, messageId: id)
        }
    }

    func features() async throws -> PbxApiClient.ExtensionFeatures {
        guard let api = client(), let extensionId = store.extensionId else { throw PbxSessionError.notSignedIn }
        return try await session.authorized { jwt in try await api.features(jwt: jwt, extensionId: extensionId) }
    }

    func setDoNotDisturb(_ enabled: Bool) async throws {
        guard let api = client(), let extensionId = store.extensionId else { throw PbxSessionError.notSignedIn }
        try await session.authorized { jwt in
            try await api.setDoNotDisturb(jwt: jwt, extensionId: extensionId, enabled: enabled)
        }
    }

    func forwards() async throws -> [PbxApiClient.CallForward] {
        guard let api = client(), let extensionId = store.extensionId else { throw PbxSessionError.notSignedIn }
        return try await session.authorized { jwt in try await api.forwards(jwt: jwt, extensionId: extensionId) }
    }

    func createForward(type: PbxApiClient.ForwardType, destination: String, ringTimeoutSecs: Int,
                       enabled: Bool) async throws -> PbxApiClient.CallForward {
        guard let api = client(), let extensionId = store.extensionId else { throw PbxSessionError.notSignedIn }
        return try await session.authorized { jwt in
            try await api.createForward(jwt: jwt, extensionId: extensionId, type: type, destination: destination,
                                        ringTimeoutSecs: ringTimeoutSecs, enabled: enabled)
        }
    }

    func updateForward(id: String, destination: String, ringTimeoutSecs: Int,
                       enabled: Bool) async throws -> PbxApiClient.CallForward {
        guard let api = client() else { throw PbxSessionError.notSignedIn }
        return try await session.authorized { jwt in
            try await api.updateForward(jwt: jwt, id: id, destination: destination,
                                        ringTimeoutSecs: ringTimeoutSecs, enabled: enabled)
        }
    }

    func inboxes() async throws -> [PbxApiClient.MessagingInbox] {
        guard let api = client(), let tenantId = store.tenantId else { throw PbxSessionError.notSignedIn }
        return try await session.authorized { jwt in try await api.messagingInboxes(jwt: jwt, tenantId: tenantId) }
    }

    func conversations(didId: String) async throws -> [PbxApiClient.MessagingConversation] {
        guard let api = client(), let tenantId = store.tenantId else { throw PbxSessionError.notSignedIn }
        return try await session.authorized { jwt in
            try await api.messagingConversations(jwt: jwt, tenantId: tenantId, didId: didId, limit: 50)
        }
    }

    func thread(didId: String, number: String) async throws -> PbxApiClient.MessagingThread {
        guard let api = client(), let tenantId = store.tenantId else { throw PbxSessionError.notSignedIn }
        return try await session.authorized { jwt in
            try await api.messagingThread(jwt: jwt, tenantId: tenantId, didId: didId, number: number,
                                          limit: MessagesModel.threadLimit)
        }
    }

    func send(didId: String, to: String, body: String, idempotencyKey: String) async throws {
        guard let api = client(), let tenantId = store.tenantId else { throw PbxSessionError.notSignedIn }
        _ = try await session.authorized { jwt in
            try await api.sendMessage(jwt: jwt, tenantId: tenantId, didId: didId, to: to, body: body,
                                      attachmentIds: [], idempotencyKey: idempotencyKey)
        }
    }

    func signOut() async {
        cachedBox = nil
        if let deviceId = store.pbxDeviceId, let api = client() {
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
