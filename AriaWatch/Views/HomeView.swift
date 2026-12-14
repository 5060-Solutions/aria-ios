import SwiftUI

/// The first screen: every main action, and the gear to settings.
struct HomeView: View {
    let state: WatchState
    let pbx: WatchPBX
    @State private var voicemail: VoicemailModel
    @State private var messages: MessagesModel
    @State private var chat: ChatModel
    @State private var recents: RecentsModel
    @State private var forwarding: ForwardingModel
    @State private var directory: WatchDirectory
    @Environment(\.scenePhase) private var scenePhase

    /// Every screen's model is made here, never in `body`: `@State` keeps the
    /// first ones for as long as this HomeView lives, which is one account
    /// (the app gives HomeView a new identity per account).
    init(state: WatchState, pbx: WatchPBX) {
        self.state = state
        self.pbx = pbx
        let glance = AccountGlance(account: state.store)
        _voicemail = State(initialValue: VoicemailModel(pbx: pbx, glance: glance))
        _messages = State(initialValue: MessagesModel(pbx: pbx))
        _chat = State(initialValue: ChatModel(pbx: pbx))
        let accountStore = state.store
        _recents = State(initialValue: RecentsModel(
            pbx: pbx, ownExtension: accountStore.account?.extensionNumber ?? "",
            seen: { glance.seen($0) }, glance: glance, outcomes: { accountStore.heldAccountOutcomes }))
        _forwarding = State(initialValue: ForwardingModel(pbx: pbx))
        // One per account, like the models above; the scope keeps another
        // account's copy on disk from ever being shown.
        let store = state.store
        let scope: @Sendable () -> String? = {
            #if DEBUG
            if WatchFixtures.enabled { return "fixture" }
            #endif
            guard let generation = store.heldGeneration else { return nil }
            return "\(generation)|\(store.tenantId ?? "")"
        }
        _directory = State(initialValue: WatchDirectory(pbx: pbx, scope: scope))
    }

    /// Chat is the extension's: with no extension id held there is nothing to ask for.
    private var hasExtension: Bool {
        #if DEBUG
        if WatchFixtures.enabled { return true }
        #endif
        return state.store.extensionId != nil
    }

    var body: some View {
        NavigationStack {
            List {
                NavigationLink {
                    TalkOnHost(pbx: pbx) { onCall, onQuickCall in
                        KeypadView(onCall: onCall, onQuickCall: onQuickCall, directory: directory)
                    }
                } label: {
                    Label("Keypad", systemImage: "circle.grid.3x3.fill")
                }
                NavigationLink {
                    RecentsView(pbx: pbx, model: recents, messages: messages, directory: directory)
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
                if chat.available, hasExtension {
                    NavigationLink {
                        ChatListView(model: chat)
                    } label: {
                        HStack {
                            Label("Chat", systemImage: "bubble.left.and.bubble.right")
                            Spacer()
                            let unread = chat.conversations.reduce(0) { $0 + $1.unreadCount }
                            if unread > 0 {
                                Text(unread, format: .number)
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .background(Color.accentColor, in: Capsule())
                                    .accessibilityLabel(Text("\(unread) unread"))
                            }
                        }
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
                                   model: forwarding)
                } label: {
                    Label("Forwarding", systemImage: "phone.arrow.right")
                }
            }
            .navigationTitle("Aria")
            .task {
                await directory.refresh()
                await voicemail.refresh()
                await messages.refresh()
                if hasExtension { await chat.refresh() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await directory.refresh() } }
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
