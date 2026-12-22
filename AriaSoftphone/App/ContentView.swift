import SwiftUI

struct ContentView: View {
    @EnvironmentObject var callManager: CallManager
    @EnvironmentObject var sipEngine: SipEngineManager
    @AppStorage("sipUsername") private var sipUsername = ""
    @AppStorage(AppAppearance.key) private var appearance = AppAppearance.system
    @ObservedObject private var updates = StoreUpdates.shared

    var body: some View {
        Group {
            // Below the published minimum, and only with no call at all: a
            // ringing, connecting or held call keeps the app (and its call
            // screen) as it is. CallKit answers from the system UI regardless.
            if updates.showsRequired(callActive: !callManager.registry.isEmpty) {
                UpdateRequiredView()
            } else if sipUsername.isEmpty {
                OnboardingView()
            } else {
                MainTabView()
            }
        }
        .preferredColorScheme(appearance.colorScheme)
        // The cold-start intro; an incoming call (CallKit/PushKit) skips it.
        .launchIntro(hasCall: callManager.activeCall != nil)
    }
}

/// The tabs, in DESIGN.md order.
enum AppTab: Hashable {
    case dialer, history, contacts, voicemail, messages, settings

    /// The tab a fixture scene opens on; the Dialer otherwise.
    init(fixtureScene: FixtureScene?) {
        switch fixtureScene {
        case .history: self = .history
        case .contacts: self = .contacts
        case .voicemail, .voicemailPlaying: self = .voicemail
        case .settings, .forwarding: self = .settings
        case .messages, .messagesThread: self = .messages
        default: self = .dialer
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .dialer: return "Dialer"
        case .history: return "History"
        case .contacts: return "Contacts"
        case .voicemail: return "Voicemail"
        case .messages: return "Messages"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .dialer: return "circle.grid.3x3.fill"
        case .history: return "clock"
        case .contacts: return "person.2"
        case .voicemail: return "recordingtape"
        case .messages: return "message"
        case .settings: return "gearshape"
        }
    }

    /// The screen a tab or sidebar row opens.
    @ViewBuilder var screen: some View {
        switch self {
        case .dialer: DialerView()
        case .history: HistoryView()
        case .contacts: ContactsView()
        case .voicemail: VoicemailView()
        case .messages: MessagesView()
        case .settings: SettingsView()
        }
    }
}

/// Opens Settings as a sheet: the iPhone has no Settings tab, so the
/// dialer's gear calls this. `nil` where Settings is a sidebar row instead.
private struct ShowAppSettingsKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var showAppSettings: (() -> Void)? {
        get { self[ShowAppSettingsKey.self] }
        set { self[ShowAppSettingsKey.self] = newValue }
    }
}

/// The Liquid Glass tab bar shell, with the call screen over it.
struct MainTabView: View {
    @EnvironmentObject var callManager: CallManager
    @EnvironmentObject var sipEngine: SipEngineManager
    @ObservedObject private var voicemail = VoicemailService.shared
    @ObservedObject private var messaging = MessagingService.shared
    @State private var selectedTab = AppTab(fixtureScene: FixtureMode.scene)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Regular width (an iPad, full screen or in a wide Split View) shows the
    /// sidebar; compact width (an iPhone, Slide Over, a narrow Split View)
    /// shows the tab bar.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// Settings, as a sheet over the tab bar (compact width only).
    @State private var showSettings = false

    /// The tab bar's tabs. At most five: iOS moves a sixth under "More",
    /// which gave the Messages thread two back buttons. Settings opens from
    /// the dialer's gear instead; the iPad sidebar keeps it as a row.
    static func tabBarTabs(hasInbox: Bool, hasVoicemail: Bool = true) -> [AppTab] {
        var tabs: [AppTab] = [.dialer, .history, .contacts]
        if hasVoicemail { tabs.append(.voicemail) }
        if hasInbox { tabs.append(.messages) }
        return tabs
    }

    var body: some View {
        ZStack {
            // The wait cards take their own row above the tabs, so they push
            // the screen down rather than lie over its header.
            VStack(spacing: 0) {
                HoldWaitCards()
                WatchSetupCardView()
                StoreUpdateBanner()
                Group {
                    if horizontalSizeClass == .regular {
                        SidebarShell(selection: $selectedTab)
                    } else {
                        tabs
                            .environment(\.showAppSettings) { showSettings = true }
                            .sheet(isPresented: $showSettings) { SettingsView() }
                    }
                }
            }
            .background(AriaColor.background)
            .tint(AriaColor.primary)
            // The full-screen call covers the tabs. VoiceOver must not read
            // the dialer's outgoing account or activate controls behind it.
            .accessibilityHidden(callManager.activeCall != nil)
            .allowsHitTesting(callManager.activeCall == nil)
            // A text notification was tapped: open its thread.
            // Settings is not a tab at compact width: a request for it (a
            // fixture scene, or a sidebar selection carried over when an iPad
            // window narrows) opens the dialer with the Settings sheet.
            .onChange(of: horizontalSizeClass, initial: true) { _, sizeClass in
                if sizeClass != .regular, selectedTab == .settings {
                    selectedTab = .dialer
                    showSettings = true
                }
            }
            .onChange(of: voicemail.showsTab) { _, visible in
                if !visible && selectedTab == .voicemail { selectedTab = .dialer }
            }
            .onChange(of: messaging.hasInbox) { _, visible in
                if !visible && selectedTab == .messages { selectedTab = .dialer }
            }
            .onChange(of: messaging.pendingThread, initial: true) { _, pending in
                guard pending != nil else { return }
                // No inbox, no Messages tab: nothing to open.
                if messaging.hasInbox { selectedTab = .messages } else { messaging.pendingThread = nil }
            }

            // Full-screen call overlay
            if callManager.activeCall != nil {
                CallView()
                    // A container element, so the controls keep their own
                    // identifiers.
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isModal)
                    .accessibilityIdentifier("call.screen")
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom))
            }
        }
        .animation(Motion.standard(reduceMotion: reduceMotion), value: callManager.activeCall != nil)
    }

    private var tabs: some View {
        TabView(selection: $selectedTab) {
            ForEach(Self.tabBarTabs(hasInbox: messaging.hasInbox, hasVoicemail: voicemail.showsTab), id: \.self) { tab in
                Tab(tab.title, systemImage: tab.systemImage, value: tab) {
                    tab.screen
                }
                .badge(badge(for: tab))
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
    }

    /// Unread voicemail and texts; nothing on the other tabs.
    private func badge(for tab: AppTab) -> Int {
        switch tab {
        case .voicemail: return voicemail.unreadCount
        case .messages: return messaging.unreadCount
        default: return 0
        }
    }
}

#Preview {
    ContentView()
        .environmentObject(CallManager.shared)
        .environmentObject(SipEngineManager.shared)
}
