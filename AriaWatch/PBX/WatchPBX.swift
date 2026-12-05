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
}

/// `WatchPBX` over the watch's own REST session.
final class LiveWatchPBX: WatchPBX {
    private let store: WatchAccountStore
    private let session: PbxSession
    private let client: () -> PbxApiClient?
    private let send: ([String: Any]) -> Void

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

    func signOut() async {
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
