import AriaKit
import SwiftUI

/// One chat: the last messages, newest at the bottom, and Reply.
struct ChatThreadView: View {
    let model: ChatModel
    let conversation: PbxApiClient.ChatConversation

    private var isOpen: Bool { model.peer?.peerId == conversation.peerId }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                if isOpen {
                    ForEach(model.messages) { message in
                        ChatBubble(message: message, peerId: conversation.peerId,
                                   name: ChatModel.name(of: conversation))
                    }
                    NavigationLink {
                        ChatReplyView(model: model, name: ChatModel.name(of: conversation))
                    } label: {
                        Label("Reply", systemImage: "arrowshape.turn.up.left")
                    }
                    .disabled(model.error != nil && model.messages.isEmpty)
                }
                if let error = model.error, model.messages.isEmpty || !isOpen {
                    Button {
                        Task { await model.open(conversation) }
                    } label: {
                        Text(error).multilineTextAlignment(.center)
                    }
                } else if !isOpen || (model.messages.isEmpty && model.error == nil) {
                    ProgressView()
                }
            }
        }
        .defaultScrollAnchor(.bottom)
        .navigationTitle(ChatModel.name(of: conversation))
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.open(conversation) }
    }
}

private struct ChatBubble: View {
    let message: PbxApiClient.ChatMessage
    let peerId: String
    let name: String

    private var mine: Bool { message.fromExtensionId != peerId }

    /// Sent or received, for VoiceOver: the bubble's side and color say it
    /// to the eye only.
    private var spokenLabel: String {
        mine ? String(localized: "You: \(message.body)") : String(localized: "\(name): \(message.body)")
    }

    var body: some View {
        Text(message.body)
            .accessibilityLabel(spokenLabel)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(mine ? Color.accentColor : Color.gray.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }
}
