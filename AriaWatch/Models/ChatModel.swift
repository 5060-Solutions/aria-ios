import AriaKit
import Foundation
import Observation

/// Internal chat on the watch: the conversation list, one open thread and
/// short replies. Loaded when a screen shows, never polled.
///
/// Like every model it belongs to one account: the home screen, and this
/// model with it, is rebuilt when the account changes. `wipe()` runs when the
/// PBX says the session has ended: it forgets everything and drops any answer
/// still on its way, which also stops a mark-read loop.
@MainActor @Observable
final class ChatModel {
    /// Conversations, newest first.
    private(set) var conversations: [PbxApiClient.ChatConversation] = []
    /// False until the PBX has answered with a conversation list, and again
    /// when it says it has no chat (a PBX without the route). Chat is shown
    /// only while this is true.
    private(set) var available = false
    /// False until the first `refresh` has answered.
    private(set) var loaded = false
    private(set) var peer: PbxApiClient.ChatConversation?
    /// The open thread, oldest first.
    private(set) var messages: [PbxApiClient.ChatMessage] = []
    private(set) var sending = false
    private(set) var error: String?

    /// The messages read when a thread opens.
    static let threadLimit = 20

    /// An unanswered send: its peer, body and client message id, so a retry
    /// cannot send twice. Any answer from the PBX that is not a retryable
    /// failure ends it.
    private struct Attempt {
        let peerId: String
        let body: String
        let id: String
    }

    private let pbx: WatchPBX
    private let makeId: () -> String
    private let sessionEnded: @MainActor () -> Void
    private var pending: Attempt?
    /// Bumped by `wipe()`: an answer asked for before it is dropped.
    private var epoch = 0

    init(pbx: WatchPBX, makeId: @escaping () -> String = { UUID().uuidString },
         sessionEnded: @escaping @MainActor () -> Void = { WatchState.shared.reload() }) {
        self.pbx = pbx
        self.makeId = makeId
        self.sessionEnded = sessionEnded
    }

    /// The name shown for a conversation: the display name, else the extension number.
    static func name(of conversation: PbxApiClient.ChatConversation) -> String {
        let name = conversation.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !name.isEmpty { return name }
        return conversation.extensionNumber.isEmpty ? String(localized: "Unknown") : conversation.extensionNumber
    }

    /// Forget everything, and drop answers asked for before: the session ended.
    func wipe() {
        epoch += 1
        pending = nil
        conversations = []
        available = false
        loaded = false
        peer = nil
        messages = []
        sending = false
        error = nil
    }

    func refresh() async {
        let asked = epoch
        do {
            let list = try await pbx.chatConversations()
            guard asked == epoch else { return }
            conversations = list.sorted { $0.lastMessageAt > $1.lastMessageAt }
            available = true
            loaded = true
            error = nil
        } catch is PbxApiClient.ChatUnavailable {
            guard asked == epoch else { return }
            conversations = []
            available = false
            loaded = true
            error = nil
        } catch {
            guard asked == epoch else { return }
            fail(error, String(localized: "Couldn't load. Tap to try again."))
        }
    }

    /// The last messages with `conversation`'s peer, then a best-effort
    /// mark-read of the incoming unread ones. The unread count drops at once
    /// and goes back up by whatever the PBX did not confirm.
    func open(_ conversation: PbxApiClient.ChatConversation) async {
        let asked = epoch
        if peer?.peerId != conversation.peerId {
            messages = []
        }
        peer = conversation
        let loadedMessages: [PbxApiClient.ChatMessage]
        do {
            loadedMessages = try await pbx.chatMessages(peerId: conversation.peerId, limit: Self.threadLimit)
        } catch {
            guard asked == epoch else { return }
            fail(error, String(localized: "Couldn't load. Tap to try again."))
            return
        }
        guard asked == epoch else { return }
        messages = loadedMessages.sorted { $0.createdAt < $1.createdAt }
        error = nil

        let unread = messages.filter { $0.fromExtensionId == conversation.peerId && !$0.isRead }
        guard !unread.isEmpty else { return }
        let before = unreadCount(of: conversation.peerId)
        setUnread(0, of: conversation.peerId)
        var confirmed = 0
        for message in unread {
            // The thread's screen went away: stop, and show what is unconfirmed.
            if Task.isCancelled { break }
            do {
                try await pbx.markChatRead(id: message.id)
                confirmed += 1
            } catch PbxSessionError.notSignedIn {
                guard asked == epoch else { return }
                wipe()
                sessionEnded()
                return
            } catch {
                // Best-effort: the count goes back up by the ones not confirmed.
            }
            guard asked == epoch else { return }
        }
        if confirmed < unread.count {
            setUnread(max(0, before - confirmed), of: conversation.peerId)
        }
    }

    /// Send `body`, trimmed, to the open thread's peer. Chat has no segments:
    /// the limit is a number of characters. A blank body is empty.
    func reply(_ text: String) async -> Bool {
        guard let peer, !sending else { return false }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch QuickReplies.chatProblem(body: body) {
        case .empty: error = String(localized: "Write a message"); return false
        case .tooLong: error = String(localized: "Too long for a chat message"); return false
        case .optedOut, nil: break
        }
        let attempt: Attempt
        if let earlier = pending, earlier.peerId == peer.peerId, earlier.body == body {
            attempt = earlier
        } else {
            attempt = Attempt(peerId: peer.peerId, body: body, id: makeId())
        }
        pending = attempt
        let asked = epoch
        error = nil
        sending = true
        defer { if asked == epoch { sending = false } }
        do {
            let sent = try await pbx.sendChat(peerId: peer.peerId, body: body, clientMessageId: attempt.id)
            guard asked == epoch else { return false }
            pending = nil
            if self.peer?.peerId == peer.peerId, !messages.contains(where: { $0.id == sent.id }) {
                messages.append(sent)
            }
            if let index = conversations.firstIndex(where: { $0.peerId == peer.peerId }) {
                let old = conversations[index]
                conversations[index] = PbxApiClient.ChatConversation(
                    peerId: old.peerId, extensionNumber: old.extensionNumber, displayName: old.displayName,
                    lastMessagePreview: Self.preview(of: sent.body), lastMessageAt: sent.createdAt,
                    lastMessageFromMe: true, unreadCount: old.unreadCount)
                conversations.sort { $0.lastMessageAt > $1.lastMessageAt }
            }
            return true
        } catch {
            guard asked == epoch else { return false }
            // An answer ends the attempt; no answer, a 401, a 408, a 429 or a
            // 5xx keeps it, so the retry carries the same id.
            if case PbxApiClient.ApiError.httpError(let code, _) = error, !Self.isRetryable(code) {
                pending = nil
            }
            fail(error, String(localized: "Couldn't send. Try again."))
            return false
        }
    }

    private static func isRetryable(_ code: Int) -> Bool {
        code == 401 || code == 408 || code == 429 || code >= 500
    }

    /// At most 120 characters, ending in an ellipsis when cut, like the PBX's.
    private static func preview(of body: String) -> String {
        body.count <= 120 ? body : String(body.prefix(119)) + "\u{2026}"
    }

    private func unreadCount(of peerId: String) -> Int {
        conversations.first { $0.peerId == peerId }?.unreadCount ?? 0
    }

    private func setUnread(_ count: Int, of peerId: String) {
        guard let index = conversations.firstIndex(where: { $0.peerId == peerId }) else { return }
        let old = conversations[index]
        conversations[index] = PbxApiClient.ChatConversation(
            peerId: old.peerId, extensionNumber: old.extensionNumber, displayName: old.displayName,
            lastMessagePreview: old.lastMessagePreview, lastMessageAt: old.lastMessageAt,
            lastMessageFromMe: old.lastMessageFromMe, unreadCount: count)
    }

    /// A signed-out session ends the account's screens; the PBX's own words
    /// for a refusal are shown, anything else gets `message`.
    private func fail(_ cause: Error, _ message: String) {
        if case PbxSessionError.notSignedIn = cause {
            wipe()
            sessionEnded()
            return
        }
        if case PbxApiClient.ApiError.httpError(let code, let text) = cause,
           ![401, 403].contains(code), !text.isEmpty {
            error = text
        } else {
            error = message
        }
    }
}
