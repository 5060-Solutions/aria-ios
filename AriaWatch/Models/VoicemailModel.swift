import AriaKit
import Foundation
import Observation

/// The voicemail list: loaded when the screen shows, never polled.
@MainActor @Observable
final class VoicemailModel {
    /// Newest first.
    private(set) var messages: [PbxApiClient.VoicemailMessage] = []
    private(set) var hasMailbox = true
    private(set) var error: String?

    private let pbx: WatchPBX
    private let sessionEnded: @MainActor () -> Void

    /// - sessionEnded: called when the PBX refused the watch's sign-in, so the
    ///   root view can switch to "Set up again".
    init(pbx: WatchPBX, sessionEnded: @escaping @MainActor () -> Void = { WatchState.shared.reload() }) {
        self.pbx = pbx
        self.sessionEnded = sessionEnded
    }

    var unreadCount: Int { messages.filter { !$0.read }.count }

    func refresh() async {
        do {
            if let list = try await pbx.voicemailMessages() {
                hasMailbox = true
                messages = list.sorted { $0.createdAt > $1.createdAt }
            } else {
                hasMailbox = false
                messages = []
            }
            error = nil
        } catch {
            fail(error, String(localized: "Couldn't load. Tap to try again."))
        }
    }

    /// Mark a message read: at once on screen, undone if the PBX refuses.
    func open(_ id: String) async {
        error = nil
        guard let index = messages.firstIndex(where: { $0.id == id }), !messages[index].read else { return }
        messages[index].read = true
        do {
            try await pbx.markVoicemailRead(id: id)
        } catch {
            if let again = messages.firstIndex(where: { $0.id == id }) { messages[again].read = false }
            fail(error, String(localized: "Couldn't mark it as read."))
        }
    }

    func delete(_ id: String) async -> Bool {
        do {
            try await pbx.deleteVoicemail(id: id)
            messages.removeAll { $0.id == id }
            error = nil
            return true
        } catch {
            fail(error, String(localized: "Couldn't delete this voicemail."))
            return false
        }
    }

    private func fail(_ cause: Error, _ message: String) {
        if case PbxSessionError.notSignedIn = cause { sessionEnded() }
        error = message
    }
}
