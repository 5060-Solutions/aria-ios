import AriaKit
import SwiftUI

/// The internal chat conversations, newest first.
struct ChatListView: View {
    let model: ChatModel

    var body: some View {
        Group {
            if let error = model.error, model.conversations.isEmpty {
                Button {
                    Task { await model.refresh() }
                } label: {
                    Text(error).multilineTextAlignment(.center)
                }
            } else if !model.loaded {
                ProgressView()
            } else if model.conversations.isEmpty {
                Text("No chats").foregroundStyle(.secondary)
            } else {
                List(model.conversations) { conversation in
                    NavigationLink {
                        ChatThreadView(model: model, conversation: conversation)
                    } label: {
                        ChatRow(conversation: conversation)
                    }
                }
            }
        }
        .navigationTitle("Chat")
        .task { await model.refresh() }
    }
}

private struct ChatRow: View {
    let conversation: PbxApiClient.ChatConversation

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(ChatModel.name(of: conversation))
                    .fontWeight(conversation.unreadCount > 0 ? .bold : .regular)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if conversation.unreadCount > 0 {
                    Text(conversation.unreadCount, format: .number)
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .background(Color.accentColor, in: Capsule())
                        .accessibilityLabel(Text("\(conversation.unreadCount) unread"))
                }
            }
            Text(conversation.lastMessagePreview)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if conversation.lastMessageAt != .distantPast {
                Text(conversation.lastMessageAt, format: .dateTime.month().day().hour().minute())
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
