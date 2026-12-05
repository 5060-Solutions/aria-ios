import AriaKit
import SwiftUI

/// Quick replies, then a field that opens the system input (dictation,
/// Scribble or keyboard). A problem shows its reason before anything is sent.
struct ReplyView: View {
    let model: MessagesModel
    let didId: String
    let to: String

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    private var optedOut: Bool { model.thread?.remoteNumber == to && model.thread?.optedOut == true }

    private var problem: QuickReplies.Problem? {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if optedOut { return .optedOut }
        return typed.isEmpty ? nil : QuickReplies.problem(body: text, optedOut: false)
    }

    /// These are sent as the text itself, so they stay inside GSM-7 (one
    /// segment up to 160 characters): a straight apostrophe, no "í", "ô" or
    /// curly quotes, which would turn the whole text into UCS-2 (70 per segment).
    private var quickReplies: [String] {
        [String(localized: "On my way"), String(localized: "Call you back soon"),
         String(localized: "Can't talk now, text me"), String(localized: "Yes"), String(localized: "No"),
         String(localized: "Thanks!")]
    }

    var body: some View {
        List {
            if let reason = reason(problem) {
                Text(reason).font(.footnote).foregroundStyle(.red)
            } else if let error = model.error {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
            TextField("Reply", text: $text)
                .submitLabel(.send)
                .onSubmit { Task { await send(text) } }
                .disabled(model.sending || optedOut)
            ForEach(quickReplies, id: \.self) { reply in
                Button(reply) { Task { await send(reply) } }
                    .disabled(model.sending || optedOut)
            }
        }
        .navigationTitle(to)
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.prepareReply(didId: didId, to: to) }
    }

    private func reason(_ problem: QuickReplies.Problem?) -> String? {
        switch problem {
        case .empty: String(localized: "Write a message")
        case .tooLong: String(localized: "Too long for a text")
        case .optedOut: String(localized: "This person opted out of texts")
        case nil: nil
        }
    }

    private func send(_ body: String) async {
        if await model.reply(didId: didId, to: to, body: body) { dismiss() }
    }
}
