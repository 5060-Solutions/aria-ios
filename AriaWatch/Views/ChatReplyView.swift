import AriaKit
import SwiftUI

/// Quick replies, then a field that opens the system input (dictation,
/// Scribble or keyboard).
struct ChatReplyView: View {
    let model: ChatModel
    let name: String

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    private var problem: QuickReplies.Problem? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : QuickReplies.chatProblem(body: text)
    }

    var body: some View {
        List {
            if problem == .tooLong {
                Text("Too long for a chat message").font(.footnote).foregroundStyle(.red)
            } else if let error = model.error {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
            TextField("Reply", text: $text)
                .submitLabel(.send)
                .onSubmit { Task { await send(text) } }
                .disabled(model.sending)
            ForEach(QuickReplyChoices.all, id: \.self) { reply in
                Button(reply) { Task { await send(reply) } }
                    .disabled(model.sending)
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func send(_ body: String) async {
        if await model.reply(body) { dismiss() }
    }
}
