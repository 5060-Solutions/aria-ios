import AriaKit
import SwiftUI

struct VoicemailListView: View {
    let pbx: WatchPBX
    let model: VoicemailModel

    var body: some View {
        Group {
            if !model.hasMailbox {
                Text("No voicemail box is set up.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            } else if let error = model.error, model.messages.isEmpty {
                Button {
                    Task { await model.refresh() }
                } label: {
                    Text(error).multilineTextAlignment(.center)
                }
            } else if model.messages.isEmpty {
                Text("No voicemail").foregroundStyle(.secondary)
            } else {
                List(model.messages) { message in
                    NavigationLink {
                        VoicemailDetailView(pbx: pbx, model: model, messageId: message.id)
                    } label: {
                        VoicemailRow(message: message)
                    }
                }
            }
        }
        .navigationTitle("Voicemail")
        .task { await model.refresh() }
    }
}

private struct VoicemailRow: View {
    let message: PbxApiClient.VoicemailMessage

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(message.read ? Color.clear : Color.accentColor)
                .frame(width: 8, height: 8)
                .accessibilityHidden(message.read)
                .accessibilityLabel(Text("Unread"))
            VStack(alignment: .leading, spacing: 0) {
                Text(message.callerId.isEmpty ? String(localized: "Unknown") : message.callerId)
                    .fontWeight(message.read ? .regular : .bold)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Text(message.createdAt, format: .relative(presentation: .named))
                    Text(Duration.seconds(message.durationSecs), format: .time(pattern: .minuteSecond))
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
    }
}
