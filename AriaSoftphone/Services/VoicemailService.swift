import AriaKit
import Foundation

/// The signed-in extension's voicemail, from the Aria PBX REST API.
///
/// Talks to the mailbox through a `VoicemailBackend`: the PBX in the app,
/// canned messages in fixture mode.
@MainActor
final class VoicemailService: ObservableObject {
    static let shared = VoicemailService(backend: VoicemailBackends.current)

    typealias Message = PbxApiClient.VoicemailMessage

    @Published private(set) var messages: [Message] = []
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?
    /// False when the extension has no mailbox.
    @Published private(set) var hasMailbox = true

    /// A provisioned dial code is useful even without a visual inbox.
    var showsTab: Bool {
        hasMailbox || !AccountSettings.load().voicemailNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var generation = 0
    private let backend: VoicemailBackend

    init(backend: VoicemailBackend) {
        self.backend = backend
    }

    var unreadCount: Int {
        messages.filter { !$0.read }.count
    }

    // MARK: - Operations

    func refresh() async {
        guard !isLoading else { return }
        let current = generation
        isLoading = true
        defer { if generation == current { isLoading = false } }

        do {
            let loaded = try await backend.messages()
            guard generation == current else { return }
            hasMailbox = loaded != nil
            messages = (loaded ?? []).sorted { $0.createdAt > $1.createdAt }
            errorMessage = nil
        } catch {
            guard generation == current else { return }
            // A failed refresh says nothing about whether the line has voicemail.
            errorMessage = Self.loadError(error)
        }
    }

    static func loadError(_ error: Error) -> String {
        switch error {
        case VoicemailError.notSignedIn, PbxSessionError.notSignedIn, PbxApiClient.ApiError.httpError(401, _):
            String(localized: "Sign in again to check voicemail.")
        default:
            String(localized: "Couldn’t update voicemail. Check your connection and try again.")
        }
    }

    func markRead(_ message: Message) async {
        guard !message.read else { return }
        do {
            try await backend.markRead(messageId: message.id)
            if let index = messages.firstIndex(where: { $0.id == message.id }) {
                messages[index].read = true
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func delete(_ message: Message) async {
        do {
            try await backend.delete(messageId: message.id)
            messages.removeAll { $0.id == message.id }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Download a message's audio to a temporary file for playback.
    func audioFile(for message: Message) async throws -> URL {
        try await backend.audioFile(messageId: message.id)
    }

    /// Forget the mailbox, e.g. on sign-out.
    func reset() {
        generation += 1
        isLoading = false
        messages = []
        backend.reset()
        hasMailbox = true
        errorMessage = nil
    }
}

// MARK: - Backend

/// Where voicemail comes from. `VoicemailService` owns the state; a backend
/// only fetches and changes messages.
protocol VoicemailBackend: AnyObject {
    /// The mailbox's messages, or nil when the extension has no mailbox.
    func messages() async throws -> [VoicemailService.Message]?
    func markRead(messageId: String) async throws
    func delete(messageId: String) async throws
    /// A local file with the message's audio, for playback.
    func audioFile(messageId: String) async throws -> URL
    /// Forget anything cached for the signed-in account.
    func reset()
}

enum VoicemailBackends {
    /// Fixtures in fixture mode, else the PBX.
    static var current: VoicemailBackend {
        #if DEBUG
        if FixtureMode.isActive { return FixtureVoicemailBackend() }
        #endif
        return PbxVoicemailBackend()
    }
}

/// The Aria PBX REST API. Authenticates with the extension-login JWT
/// `AccountSession` stores, through `PbxSession`, which logs in again and
/// retries once when it has expired.
final class PbxVoicemailBackend: VoicemailBackend {
    // A cached ID can outlive a mailbox. Recheck metadata periodically and
    // immediately after a stale list response, without polling during audio.
    private var cachedBox: (id: String, account: AccountSettings, checked: Date)?

    func messages() async throws -> [VoicemailService.Message]? {
        try await authorized { client, jwt -> [VoicemailService.Message]? in
            guard let boxId = try await self.resolveBox(client: client, jwt: jwt) else {
                return nil
            }
            do {
                return try await client.voicemailMessages(jwt: jwt, boxId: boxId)
            } catch PbxApiClient.ApiError.httpError(403, _) {
                self.cachedBox = nil
                return nil
            } catch PbxApiClient.ApiError.httpError(404, _) {
                self.cachedBox = nil
                guard let fresh = try await self.resolveBox(client: client, jwt: jwt) else { return nil }
                return try await client.voicemailMessages(jwt: jwt, boxId: fresh)
            }
        }
    }

    func markRead(messageId: String) async throws {
        try await authorized { client, jwt in
            try await client.markVoicemailRead(jwt: jwt, messageId: messageId)
        }
    }

    func delete(messageId: String) async throws {
        try await authorized { client, jwt in
            try await client.deleteVoicemail(jwt: jwt, messageId: messageId)
        }
    }

    func audioFile(messageId: String) async throws -> URL {
        try await authorized { client, jwt in
            try await client.downloadVoicemailAudio(jwt: jwt, messageId: messageId)
        }
    }

    func reset() {
        cachedBox = nil
    }

    // MARK: - Auth

    /// The mailbox for the extension this credential acts as. `/me` is the
    /// authoritative answer; the id stored at login is the fallback.
    private func resolveBox(client: PbxApiClient, jwt: String) async throws -> String? {
        let account = AccountSettings.load()
        if let cachedBox, cachedBox.account == account, Date().timeIntervalSince(cachedBox.checked) < 60 {
            return cachedBox.id
        }

        var extensionId = (try? await client.identity(jwt: jwt))?.actingExtension ?? ""
        if extensionId.isEmpty {
            extensionId = UserDefaults.standard.string(forKey: AccountSettings.Key.extensionId) ?? ""
        }
        guard !extensionId.isEmpty else { throw VoicemailError.notSignedIn }

        let box = try await client.voicemailBox(jwt: jwt, extensionId: extensionId)
        cachedBox = box.map { ($0.id, account, Date()) }
        return box?.id
    }

    private func authorized<T>(
        _ operation: (PbxApiClient, String) async throws -> T
    ) async throws -> T {
        let apiUrl = AccountSettings.load().apiUrl
        guard !apiUrl.isEmpty, KeychainStore.get(KeychainStore.jwtKey) != nil else {
            throw VoicemailError.notSignedIn
        }
        let client = PbxApiClient(baseUrl: apiUrl)
        return try await PbxSession.shared.authorized { jwt in
            try await operation(client, jwt)
        }
    }
}

enum VoicemailError: LocalizedError {
    case notSignedIn

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "Sign in to see your voicemail."
        }
    }
}
