import AriaKit
import Foundation
import Observation

/// Text messages on the watch: the conversations of every inbox, one thread
/// at a time, and short replies. Loaded when a screen shows, never polled.
@MainActor @Observable
final class MessagesModel {
    struct Row: Identifiable, Equatable {
        let didId: String
        let conversation: PbxApiClient.MessagingConversation
        var id: String { "\(didId)|\(conversation.remoteNumber)" }
    }

    private(set) var inboxes: [PbxApiClient.MessagingInbox] = []
    /// Every inbox's conversations, newest first.
    private(set) var rows: [Row] = []
    private(set) var thread: PbxApiClient.MessagingThread?
    /// The inbox `thread` belongs to: two inboxes can text the same number.
    private(set) var threadDidId: String?
    /// `thread`'s messages, oldest first, sorted once when it loads.
    private(set) var threadMessages: [PbxApiClient.MessagingMessage] = []
    private(set) var sending = false
    private(set) var error: String?
    /// False until the first `refresh` has answered.
    private(set) var loaded = false

    /// An unanswered send: its body and idempotency key, so a retry cannot
    /// text twice. Any answer from the PBX, even a refusal, ends it.
    private struct Attempt {
        let didId: String
        let to: String
        let body: String
        let key: String
    }

    private let pbx: WatchPBX
    private let makeKey: () -> String
    private let sessionEnded: @MainActor () -> Void
    private var pending: Attempt?

    /// The messages read when a thread opens.
    static let threadLimit = 20

    init(pbx: WatchPBX, makeKey: @escaping () -> String = { UUID().uuidString },
         sessionEnded: @escaping @MainActor () -> Void = { WatchState.shared.reload() }) {
        self.pbx = pbx
        self.makeKey = makeKey
        self.sessionEnded = sessionEnded
    }

    /// The inbox a new text to someone goes from.
    var defaultInbox: PbxApiClient.MessagingInbox? { inboxes.first { $0.enabled } }

    /// One inbox failing (a 404 for a number just unassigned) must not hide
    /// the others: it keeps what it had. The failure shows only when the
    /// inboxes themselves cannot be listed or every inbox failed.
    func refresh() async {
        let list: [PbxApiClient.MessagingInbox]
        do {
            list = try await pbx.inboxes()
        } catch {
            fail(error, String(localized: "Couldn't load. Tap to try again."))
            return
        }
        var merged: [Row] = []
        var firstFailure: Error?
        var answered = 0
        for inbox in list {
            do {
                let conversations = try await pbx.conversations(didId: inbox.didId)
                merged += conversations.map { Row(didId: inbox.didId, conversation: $0) }
                answered += 1
            } catch {
                firstFailure = firstFailure ?? error
                if case PbxSessionError.notSignedIn = error { sessionEnded() }
                merged += rows.filter { $0.didId == inbox.didId }
            }
        }
        inboxes = list
        rows = merged.sorted { $0.conversation.lastAt > $1.conversation.lastAt }
        if let firstFailure, answered == 0 {
            // Nothing loaded for any inbox: say so (and keep the earlier rows).
            fail(firstFailure, String(localized: "Couldn't load. Tap to try again."))
        } else {
            error = nil
            loaded = true
        }
    }

    /// Whether `thread` is the one between inbox `didId` and `number`.
    func isThread(didId: String, number: String) -> Bool {
        thread != nil && threadDidId == didId && thread?.remoteNumber == number
    }

    /// The last messages between inbox `didId` and `number`.
    func open(didId: String, number: String) async {
        if !isThread(didId: didId, number: number) {
            thread = nil
            threadDidId = nil
            threadMessages = []
        }
        do {
            let loaded = try await pbx.thread(didId: didId, number: number)
            thread = loaded
            threadDidId = didId
            threadMessages = loaded.messages.sorted { $0.createdAt < $1.createdAt }
            error = nil
        } catch {
            fail(error, String(localized: "Couldn't load. Tap to try again."))
        }
    }

    /// Reply opened for `to`: drop an old error and make sure the thread is
    /// loaded, so an opted-out number shows its reason before anything is sent.
    func prepareReply(didId: String, to: String) async {
        error = nil
        await loadThreadIfNeeded(didId: didId, number: to)
    }

    private func loadThreadIfNeeded(didId: String, number: String) async {
        if !isThread(didId: didId, number: number) { await open(didId: didId, number: number) }
    }

    /// Send `body`. A failed send keeps its key: sending the same body to the
    /// same number again reuses it.
    func reply(didId: String, to: String, body: String) async -> Bool {
        await loadThreadIfNeeded(didId: didId, number: to)
        let optedOut = isThread(didId: didId, number: to) && thread?.optedOut == true
        switch QuickReplies.problem(body: body, optedOut: optedOut) {
        case .empty: error = String(localized: "Write a message"); return false
        case .tooLong: error = String(localized: "Too long for a text"); return false
        case .optedOut: error = String(localized: "This person opted out of texts"); return false
        case nil: break
        }
        let attempt: Attempt
        if let earlier = pending, earlier.didId == didId, earlier.to == to, earlier.body == body {
            attempt = earlier
        } else {
            attempt = Attempt(didId: didId, to: to, body: body, key: makeKey())
        }
        pending = attempt
        error = nil
        sending = true
        defer { sending = false }
        do {
            try await pbx.send(didId: didId, to: to, body: body, idempotencyKey: attempt.key)
            pending = nil
            if isThread(didId: didId, number: to) { await open(didId: didId, number: to) }
            return true
        } catch {
            if case PbxApiClient.ApiError.httpError = error { pending = nil }
            fail(error, String(localized: "Couldn't send. Try again."))
            return false
        }
    }

    /// The PBX's own words for a refusal (the carrier's reason); a plain
    /// message for anything else.
    private func fail(_ cause: Error, _ message: String) {
        if case PbxSessionError.notSignedIn = cause { sessionEnded() }
        if case PbxApiClient.ApiError.httpError(let code, let text) = cause,
           ![401, 403].contains(code), !text.isEmpty {
            error = text
        } else {
            error = message
        }
    }
}
