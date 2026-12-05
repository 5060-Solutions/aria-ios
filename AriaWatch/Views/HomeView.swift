import SwiftUI

/// The first screen: every main action, and the gear to settings.
struct HomeView: View {
    let state: WatchState
    let pbx: WatchPBX
    @State private var voicemail: VoicemailModel
    @State private var messages: MessagesModel

    init(state: WatchState, pbx: WatchPBX) {
        self.state = state
        self.pbx = pbx
        _voicemail = State(initialValue: VoicemailModel(pbx: pbx, glance: AccountGlance(account: state.store)))
        _messages = State(initialValue: MessagesModel(pbx: pbx))
    }

    var body: some View {
        NavigationStack {
            List {
                NavigationLink {
                    TalkOnHost(pbx: pbx) { onCall, onQuickCall in
                        KeypadView(onCall: onCall, onQuickCall: onQuickCall)
                    }
                } label: {
                    Label("Keypad", systemImage: "circle.grid.3x3.fill")
                }
                NavigationLink {
                    let glance = AccountGlance(account: state.store)
                    RecentsView(pbx: pbx, model: RecentsModel(
                        pbx: pbx, ownExtension: state.store.account?.extensionNumber ?? "",
                        seen: { glance.seen($0) }, glance: glance),
                        messages: messages)
                } label: {
                    Label("Recents", systemImage: "clock")
                }
                if !messages.inboxes.isEmpty {
                    NavigationLink {
                        MessagesView(model: messages)
                    } label: {
                        Label("Messages", systemImage: "message")
                    }
                }
                NavigationLink {
                    VoicemailListView(pbx: pbx, model: voicemail)
                } label: {
                    HStack {
                        Label("Voicemail", systemImage: "recordingtape")
                        Spacer()
                        if voicemail.unreadCount > 0 {
                            Text(voicemail.unreadCount, format: .number)
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .background(Color.accentColor, in: Capsule())
                                .accessibilityLabel(Text("\(voicemail.unreadCount) unread"))
                        }
                    }
                }
                NavigationLink {
                    ForwardingView(pbx: pbx, ownExtension: state.store.account?.extensionNumber ?? "",
                                   model: ForwardingModel(pbx: pbx))
                } label: {
                    Label("Forwarding", systemImage: "phone.arrow.right")
                }
            }
            .navigationTitle("Aria")
            .task {
                await voicemail.refresh()
                await messages.refresh()
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        WatchSettingsView(state: state, pbx: pbx)
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
            }
        }
    }
}
