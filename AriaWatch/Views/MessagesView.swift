import AriaKit
import SwiftUI

/// The conversations of every inbox, newest first.
struct MessagesView: View {
    let model: MessagesModel

    var body: some View {
        Group {
            if let error = model.error, model.rows.isEmpty {
                Button {
                    Task { await model.refresh() }
                } label: {
                    Text(error).multilineTextAlignment(.center)
                }
            } else if !model.loaded {
                ProgressView()
            } else if model.rows.isEmpty {
                Text("No messages").foregroundStyle(.secondary)
            } else {
                List(model.rows) { row in
                    NavigationLink {
                        ThreadView(model: model, didId: row.didId, number: row.conversation.remoteNumber)
                    } label: {
                        MessageRow(conversation: row.conversation)
                    }
                }
            }
        }
        .navigationTitle("Messages")
        .task { await model.refresh() }
    }
}

private struct MessageRow: View {
    let conversation: PbxApiClient.MessagingConversation

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(conversation.remoteNumber.isEmpty ? String(localized: "Unknown") : conversation.remoteNumber)
                .fontWeight(conversation.lastDirection == "inbound" ? .bold : .regular)
                .lineLimit(1)
            if conversation.optedOut {
                Text("Opted out")
                    .font(.caption2)
                    .foregroundStyle(.red)
            } else {
                Text(conversation.lastBody.isEmpty && conversation.lastHasMedia
                     ? String(localized: "Photo") : conversation.lastBody)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }
}
