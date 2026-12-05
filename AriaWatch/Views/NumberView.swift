import AriaKit
import SwiftUI

/// The green Call button: tap and long-press go to the caller's handlers.
/// A gesture view, so its accessibility is spelled out: a button whose
/// activation is the tap, with the long-press as a named action.
struct CallButton: View {
    var title: LocalizedStringKey = "Call"
    var systemImage = "phone.fill"
    let enabled: Bool
    let onTap: () -> Void
    /// Without one the button has no long-press.
    var onLongPress: (() -> Void)?

    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(.green.opacity(enabled ? 1 : 0.35), in: Capsule())
            .foregroundStyle(.white)
            .contentShape(Capsule())
            .onTapGesture { if enabled { onTap() } }
            .onLongPressGesture { if enabled { onLongPress?() } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if enabled { onTap() } }
            .accessibilityActions {
                if let onLongPress {
                    Button("Call with last choice") { if enabled { onLongPress() } }
                }
            }
            .disabled(!enabled)
    }
}

/// One recent caller: who it is and a Call button.
struct NumberView: View {
    let recent: RecentCall
    var onCall: ((String) -> Void)?
    var onQuickCall: ((String) -> Void)?
    /// Texts: a Message button shows when the number can be texted and an
    /// inbox exists.
    var messages: MessagesModel?

    var body: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Text(recent.name ?? displayNumber)
                .font(.headline)
                .multilineTextAlignment(.center)
            if recent.name != nil {
                Text(displayNumber)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            CallButton(enabled: recent.dialable != nil && onCall != nil,
                       onTap: { recent.dialable.map { onCall?($0) } },
                       onLongPress: { recent.dialable.map { onQuickCall?($0) } })
            if let messages, let inbox = messages.defaultInbox, let to = MessageNumber.e164(recent.number) {
                NavigationLink {
                    ReplyView(model: messages, didId: inbox.didId, to: to)
                } label: {
                    Label("Message", systemImage: "message.fill")
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    private var displayNumber: String {
        recent.number.isEmpty ? String(localized: "Unknown") : recent.number
    }
}
