import AriaKit
import SwiftUI

struct RecentsView: View {
    let pbx: WatchPBX
    let model: RecentsModel
    var messages: MessagesModel?

    var body: some View {
        Group {
            switch model.state {
            case .loading:
                ProgressView()
            case .failed(let message):
                Button {
                    Task { await model.refresh() }
                } label: {
                    Text(message).multilineTextAlignment(.center)
                }
            case .loaded(let calls) where calls.isEmpty:
                Text("No recent calls").foregroundStyle(.secondary)
            case .loaded(let calls):
                List(calls) { call in
                    NavigationLink {
                        TalkOnHost(pbx: pbx) { onCall, onQuickCall in
                            NumberView(recent: call, onCall: onCall, onQuickCall: onQuickCall, messages: messages)
                        }
                    } label: {
                        RecentRow(call: call)
                    }
                }
            }
        }
        .navigationTitle("Recents")
        .task { await model.refresh() }
    }
}

extension RecentCall {
    /// What VoiceOver says for the call's icon.
    var directionLabel: String {
        if missed { return String(localized: "Missed") }
        return outbound ? String(localized: "Outgoing") : String(localized: "Incoming")
    }
}

private struct RecentRow: View {
    let call: RecentCall

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: call.outbound ? "phone.arrow.up.right" : "phone.arrow.down.left")
                .foregroundStyle(call.missed ? .red : .secondary)
                .accessibilityLabel(call.directionLabel)
            VStack(alignment: .leading, spacing: 0) {
                Text(call.name ?? (call.number.isEmpty ? String(localized: "Unknown") : call.number))
                    .foregroundStyle(call.missed ? .red : .primary)
                    .lineLimit(1)
                Text(call.startedAt, format: .dateTime.month().day().hour().minute())
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
