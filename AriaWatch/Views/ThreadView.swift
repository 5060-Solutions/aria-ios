import AriaKit
import SwiftUI

/// One conversation: the last messages, newest at the bottom, and Reply.
struct ThreadView: View {
    let model: MessagesModel
    let didId: String
    let number: String

    private var thread: PbxApiClient.MessagingThread? {
        model.isThread(didId: didId, number: number) ? model.thread : nil
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                if let thread {
                    ForEach(model.threadMessages) { message in
                        Bubble(message: message, number: number)
                    }
                    if thread.optedOut {
                        Text("Opted out")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    } else {
                        NavigationLink {
                            ReplyView(model: model, didId: didId, to: number)
                        } label: {
                            Label("Reply", systemImage: "arrowshape.turn.up.left")
                        }
                    }
                } else if let error = model.error {
                    Button {
                        Task { await model.open(didId: didId, number: number) }
                    } label: {
                        Text(error).multilineTextAlignment(.center)
                    }
                } else {
                    ProgressView()
                }
            }
        }
        .defaultScrollAnchor(.bottom)
        .navigationTitle(number)
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.open(didId: didId, number: number) }
    }
}

private struct Bubble: View {
    let message: PbxApiClient.MessagingMessage
    let number: String

    private var shownBody: String {
        message.body.isEmpty && !message.attachments.isEmpty ? String(localized: "Photo") : message.body
    }

    /// Sent or received, for VoiceOver: the bubble's side and color say it
    /// to the eye only.
    private var spokenLabel: String {
        message.isOutbound
            ? String(localized: "You: \(shownBody)")
            : String(localized: "\(number): \(shownBody)")
    }

    var body: some View {
        VStack(alignment: message.isOutbound ? .trailing : .leading, spacing: 1) {
            Text(shownBody)
                .accessibilityLabel(spokenLabel)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(message.isOutbound ? Color.accentColor : Color.gray.opacity(0.3),
                            in: RoundedRectangle(cornerRadius: 12))
            if message.status == "failed" {
                Text(message.errorMessage ?? String(localized: "Couldn't send. Try again."))
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.isOutbound ? .trailing : .leading)
    }
}
