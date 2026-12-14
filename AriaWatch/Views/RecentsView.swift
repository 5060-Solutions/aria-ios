import AriaKit
import SwiftUI
import UIKit

struct RecentsView: View {
    let pbx: WatchPBX
    let model: RecentsModel
    var messages: MessagesModel?
    var directory: WatchDirectory?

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
                List(calls) { listed in
                    let call = listed.named(by: directory)
                    NavigationLink {
                        TalkOnHost(pbx: pbx) { onCall, onQuickCall in
                            NumberView(recent: call, onCall: onCall, onQuickCall: onQuickCall, messages: messages)
                        }
                    } label: {
                        RecentRow(call: call, entry: directory?.entry(for: call.number), directory: directory)
                    }
                }
            }
        }
        .navigationTitle("Recents")
        .task { await model.refresh() }
    }
}

extension RecentCall {
    /// The call with the company directory's name when the PBX's record has
    /// none.
    @MainActor
    func named(by directory: WatchDirectory?) -> RecentCall {
        guard name == nil, let found = directory?.name(for: number) else { return self }
        return RecentCall(id: id, name: found, number: number, dialable: dialable, outbound: outbound,
                          missed: missed, startedAt: startedAt, outcome: outcome)
    }

    /// The phone's History words for an outcome only the phone knows; nil to
    /// go by the PBX's record.
    var outcomeLabel: String? {
        switch outcome {
        case .answeredElsewhere: return String(localized: "Answered elsewhere")
        case .missedOnAnotherCall: return String(localized: "Missed while on another call")
        case .declined: return String(localized: "Declined")
        case nil: return nil
        }
    }

    /// What VoiceOver says for the call's icon.
    var directionLabel: String {
        if let outcomeLabel { return outcomeLabel }
        if missed { return String(localized: "Missed") }
        return outbound ? String(localized: "Outgoing") : String(localized: "Incoming")
    }
}

private struct RecentRow: View {
    let call: RecentCall
    var entry: DirectoryEntry?
    var directory: WatchDirectory?

    var body: some View {
        HStack(spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                if let entry, let directory, entry.photo != nil {
                    DirectoryPhotoView(entry: entry, directory: directory)
                        .frame(width: 28, height: 28)
                    Image(systemName: call.outbound ? "arrow.up.right" : "arrow.down.left")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(call.missed ? .red : .white)
                        .padding(2)
                        .background(.black, in: Circle())
                        .accessibilityLabel(call.directionLabel)
                } else {
                    Image(systemName: call.outbound ? "phone.arrow.up.right" : "phone.arrow.down.left")
                        .foregroundStyle(call.missed ? .red : .secondary)
                        .accessibilityLabel(call.directionLabel)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(call.name ?? (call.number.isEmpty ? String(localized: "Unknown") : call.number))
                    .foregroundStyle(call.missed ? .red : .primary)
                    .lineLimit(1)
                if let label = call.outcomeLabel {
                    Text(label)
                        .font(.caption2)
                        .foregroundStyle(call.missed ? .red : .secondary)
                        .lineLimit(2)
                        // The icon already says it to VoiceOver.
                        .accessibilityHidden(true)
                }
                Text(call.startedAt, format: .dateTime.month().day().hour().minute())
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// A directory entry's 96 px photo in a circle, blank until it loads.
struct DirectoryPhotoView: View {
    let entry: DirectoryEntry
    let directory: WatchDirectory
    @State private var data: Data?

    var body: some View {
        Group {
            if let image = (data ?? directory.cachedPhoto(for: entry)).flatMap(UIImage.init(data:)) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Circle().fill(.gray.opacity(0.3))
            }
        }
        .clipShape(Circle())
        .accessibilityHidden(true)
        .task(id: entry.photo?.etag) { data = await directory.photo(for: entry) }
    }
}
