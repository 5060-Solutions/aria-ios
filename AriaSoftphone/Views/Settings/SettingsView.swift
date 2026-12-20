import SwiftUI

// MARK: - App version

enum AppVersion {
    /// "1.0.0 (1)": the marketing version and build number from Info.plist,
    /// which take them from MARKETING_VERSION and CURRENT_PROJECT_VERSION.
    static func describe(_ info: [String: Any]?) -> String {
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        guard let build = info?["CFBundleVersion"] as? String, !build.isEmpty else { return version }
        return "\(version) (\(build))"
    }

    static var current: String { describe(Bundle.main.infoDictionary) }
}

// MARK: - Appearance

/// The Appearance setting: follow the system, or force light or dark.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    static let key = "appAppearance"

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    /// For `preferredColorScheme`; nil follows the system.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

// MARK: - About links

enum AboutLinks {
    static let website = URL(string: "https://aria-softphone.com")!
    /// Third-party components and their licences, as the desktop links.
    static let acknowledgements = URL(string: "https://github.com/5060-Solutions/aria/network/dependencies")!
}

/// Compact index shared by the phone sheet and the iPad sidebar.
struct SettingsView: View {
    @EnvironmentObject var sipEngine: SipEngineManager
    @ObservedObject private var session = AccountSession.shared
    @ObservedObject private var lines = PhoneLines.shared
    @State private var showAdd = false
    @State private var showLink = false
    @State private var showManual = false
    @ObservedObject private var directory = CompanyDirectory.shared

    @AppStorage("sipUsername") private var sipUsername = ""
    @AppStorage("sipDomain") private var sipDomain = ""
    @AppStorage("sipPort") private var sipPort = 0
    @AppStorage("sipDisplayName") private var sipDisplayName = ""
    @AppStorage("sipRegistrar") private var sipRegistrar = ""
    @AppStorage("sipTransport") private var sipTransport = AccountSettings.defaultTransport
    // PBX auth state. The JWT itself lives in the Keychain; `session`
    // reports whether one is held.
    @AppStorage("pbxDeviceId") private var pbxDeviceId = ""
    @AppStorage(AppAppearance.key) private var appearance = AppAppearance.system

    @State private var showQRScanner = false
    @State private var showSignOutAlert = false
    @State private var showConnection = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isSignedIn: Bool { session.hasSession && !pbxDeviceId.isEmpty }
    private var hasAccount: Bool { !sipUsername.isEmpty }

    @ObservedObject private var watch = WatchPairingController.shared
    @ObservedObject private var hold = HoldForMeModel.shared
    @State private var query = ""
    @FocusState private var searching: Bool
    @State private var routes: [SettingsMenu.Route] = FixtureMode.shows(.forwarding)
        ? [.init(page: .calling, target: .forwarding)] : []

    private var menu: SettingsMenu {
        SettingsMenu(hasAccount: hasAccount, canEditPhoto: YourPhotoRow.isShown(directory: directory),
                     hasWatch: !FixtureMode.isActive && watch.section != .unsupported,
                     hasHold: hold.available, hasTranscription: sipEngine.aiAvailable(),
                     multiple: lines.snapshot.multiple)
    }

    var body: some View {
        let index = menu
        let results = index.results(for: query)
        NavigationStack(path: $routes) {
            ScrollView {
                VStack(spacing: Space.s) {
                    if results.isEmpty {
                        EmptyState(systemImage: "magnifyingglass", title: Text("No matching settings"),
                                   message: Text("Try a different setting or a shorter word."))
                    } else {
                        if let first = results.first, first.id == .account && query.isEmpty {
                            SectionCard { menuRow(first) }
                        }
                        SectionCard {
                            let rows = results.filter { !query.isEmpty || $0.id != .account }
                            ForEach(rows) { result in
                                if result.id != rows.first?.id { RowDivider() }
                                menuRow(result)
                            }
                        }
                    }
                }
                .padding(.horizontal, Space.screenMargin)
                .padding(.vertical, Space.s)
                .readableWidth()
            }
            .background(AriaColor.background)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Search settings")
            .searchFocused($searching)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .onSubmit(of: .search) {
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let first = results.first {
                    open(first)
                } else {
                    searching = false
                }
            }
            .navigationDestination(for: SettingsMenu.Route.self) { route in
                if let title = index.title(route.page) {
                    destination(route, title: title)
                }
            }
        }
        .onChange(of: hasAccount) { _, _ in
            routes.removeAll()
            query = ""
        }
        .onChange(of: index.pages) { _, pages in
            if let page = routes.first?.page, !pages.contains(page) { routes.removeAll() }
        }
    }

    private func open(_ result: SettingsMenu.Result) {
        searching = false
        routes.append(result.route)
    }

    private func menuRow(_ result: SettingsMenu.Result) -> some View {
        Button { open(result) } label: {
            HStack(spacing: Space.s) {
                if result.id == .account && hasAccount && result.detail == nil {
                    accountAvatar
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: result.id.icon)
                        .font(.body)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .foregroundStyle(AriaColor.primary)
                        .frame(width: ComponentSize.rowIcon)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: Space.hairline) {
                    Text(result.title)
                        .ariaFont(.body)
                        .foregroundStyle(AriaColor.onSurface)
                    if let detail = result.detail ?? (result.id == .account ? accountSummary : nil) {
                        Text(detail)
                            .ariaFont(.bodySmall)
                            .foregroundStyle(AriaColor.onSurfaceVariant)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AriaColor.onSurfaceVariant)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, Space.xs)
            .frame(minHeight: ComponentSize.row)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.menu.\(result.id.rawValue)")
    }

    private var accountSummary: String {
        guard hasAccount else { return String(localized: "Not signed in") }
        let accounts = lines.snapshot
        if accounts.multiple, let line = accounts.outgoing {
            return String(localized: "From \(line.address)")
        }
        return (sipDisplayName.isEmpty ? sipUsername : sipDisplayName) + " · " + sipEngine.connectionState.label
    }

    @ViewBuilder private var accountAvatar: some View {
        if let own = directory.ownEntry {
            DirectoryAvatar(entry: own)
        } else {
            Avatar(name: sipDisplayName.isEmpty ? sipUsername : sipDisplayName)
        }
    }

    @ViewBuilder private func destination(_ route: SettingsMenu.Route, title: String) -> some View {
        switch route.target {
        case .codecs: CodecSettingsView()
        case .diagnostics: DiagnosticsView()
        case .forwarding: ForwardingView()
        case .recordings: RecordingsView()
        case .transcription: TranscriptionView()
        default:
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: Space.sectionGap) {
                        sections(route)
                    }
                    .padding(.horizontal, Space.screenMargin)
                    .padding(.top, Space.xs)
                    .padding(.bottom, Space.xxl)
                    .readableWidth()
                }
                .background(AriaColor.background)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .onAppear {
                    if let target = route.target { proxy.scrollTo(target, anchor: .top) }
                }
            }
        }
    }

    @ViewBuilder private func sections(_ route: SettingsMenu.Route) -> some View {
        switch route.page {
        case .account:
            if lines.snapshot.multiple {
                CallingLineChoices(managing: true).id(SettingsMenu.Target.outgoing)
            }
            accountSection(showPhoto: route.target == .photo)
                .sheet(isPresented: $showQRScanner) {
                    ProvisioningFlowView { credentials in
                        try await session.connect(credentials)
                        showQRScanner = false
                    }
                }
                .sheet(isPresented: $showConnection) { ConnectionSheet() }
                .sheet(isPresented: $showManual) { ManualSetupView() }
                .sheet(isPresented: $showLink) { SetupLinkEntryView() }
            if hasAccount {
                AriaButton(lines.snapshot.multiple ? "Sign out of all accounts" : "Sign Out", systemImage: "rectangle.portrait.and.arrow.right",
                           kind: .destructive, size: .primary, fullWidth: true) {
                    showSignOutAlert = true
                }
                .id(SettingsMenu.Target.signOut)
                .accessibilityIdentifier("settings.signOut")
                .alert(lines.snapshot.multiple ? "Sign out of all accounts" : "Sign Out?", isPresented: $showSignOutAlert) {
                    Button("Cancel", role: .cancel) {}
                    Button("Sign Out", role: .destructive) { session.signOut() }
                } message: {
                    if lines.snapshot.multiple {
                        Text("All lines will stop ringing on this phone. Signing out also clears call history on this phone.")
                    } else {
                        Text("You will need your setup QR code or link to sign in again.")
                    }
                }
            }
        case .calling:
            VideoSettingsSection().id(SettingsMenu.Target.video)
            CallingSection().id(SettingsMenu.Target.calling)
            CallHandoffSection().id(SettingsMenu.Target.handoff)
            HoldForMeSection().id(SettingsMenu.Target.hold)
            CallerVerificationSection().id(SettingsMenu.Target.verification)
        case .audio:
            if hasAccount { AudioRecordingSection() }
            if sipEngine.aiAvailable() { transcriptionSection }
        case .watch: WatchSection()
        case .security: SecuritySection(hasAccount: hasAccount)
        case .appearance:
            appearanceSection
            languageSection.id(SettingsMenu.Target.language)
        case .advanced: AdvancedSettingsSection()
        case .about: aboutSection
        }
    }

    // MARK: - Account

    private func accountSection(showPhoto: Bool) -> some View {
        SectionCard(title: lines.snapshot.multiple ? Text("Primary account") : nil) {
            if hasAccount {
                HStack(spacing: Space.s) {
                    accountAvatar
                    VStack(alignment: .leading, spacing: Space.hairline) {
                        Text(sipDisplayName.isEmpty ? String(localized: "Extension \(sipUsername)") : sipDisplayName)
                            .ariaFont(.title)
                            .foregroundStyle(AriaColor.onSurface)
                        Text("Ext \(sipUsername) · \(sipDomain.breakingAtDots)")
                            .ariaFont(.bodySmall)
                            .foregroundStyle(AriaColor.onSurfaceVariant)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
                .padding(.vertical, Space.s)

                StatusChip(accountName: "", state: sipEngine.connectionState) {
                    showConnection = true
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, Space.s)

                RowDivider()
                YourPhotoRow(expanded: showPhoto).id(SettingsMenu.Target.photo)
                DetailRow(label: "Server", value: dynamicTypeSize.isAccessibilitySize
                          ? (sipRegistrar.isEmpty ? sipDomain : sipRegistrar).breakingAtDots
                          : (sipRegistrar.isEmpty ? sipDomain : sipRegistrar))
                RowDivider()
                DetailRow(label: "SIP transport", value: transportLabel)

                if let error = session.errorMessage {
                    Banner(message: .error(error))
                        .padding(.vertical, Space.s)
                }

                VStack(spacing: Space.s) {
                    if !isSignedIn || session.errorMessage != nil {
                        AriaButton(isSignedIn ? "Reconnect" : "Sign In", kind: .prominent, size: .primary,
                                   fullWidth: true, isLoading: session.isConnecting) {
                            session.login()
                        }
                        .disabled(sipDomain.isEmpty)
                    }
                    if isSignedIn {
                        AriaButton("Add account", systemImage: "plus", kind: .standard, fullWidth: true) {
                            showAdd = true
                        }
                        .id(SettingsMenu.Target.addAccount)
                        .accessibilityIdentifier("settings.addAccount")
                        .confirmationDialog("Add account", isPresented: $showAdd, titleVisibility: .visible) {
                            Button("Scan Setup Code") { showQRScanner = true }
                            Button("Open Setup Link") { showLink = true }
                            Button("Enter Manually") { showManual = true }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Add another line for calls. Voicemail, messages and watch pairing stay with your primary account.")
                        }
                    } else {
                        AriaButton("Scan New Setup Code", systemImage: "qrcode.viewfinder", fullWidth: true) {
                            showQRScanner = true
                        }
                    }
                }
                .padding(.vertical, Space.s)
            } else {
                VStack(alignment: .leading, spacing: Space.s) {
                    Text("Not signed in")
                        .ariaFont(.title)
                        .foregroundStyle(AriaColor.onSurface)
                    Text("Scan the setup code from your phone system to sign in.")
                        .ariaFont(.bodySmall)
                        .foregroundStyle(AriaColor.onSurfaceVariant)
                    AriaButton("Scan Setup Code", systemImage: "qrcode.viewfinder", kind: .prominent,
                               size: .primary, fullWidth: true) {
                        showQRScanner = true
                    }
                    .padding(.top, Space.xs)
                }
                .padding(.vertical, Space.m)
            }
        }
    }

    /// "TLS · 5061", with the defaults the call path applies.
    private var transportLabel: String {
        var account = AccountSettings.load()
        account.transport = sipTransport
        account.port = sipPort
        return "\(account.effectiveTransport.uppercased()) · \(account.effectivePort)"
    }

    // MARK: - Appearance

    private var appearanceSection: some View {
        SectionCard(title: Text("Appearance")) {
            Picker("Theme", selection: $appearance) {
                ForEach(AppAppearance.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .padding(.vertical, Space.s)
        }
    }

    // MARK: - Language

    /// The language is chosen in iOS Settings > Aria > Language; the app
    /// shows the current one and opens that page.
    private var languageSection: some View {
        SectionCard(title: Text("Language"),
                    footer: Text("Choose the language Aria uses in iOS Settings.")) {
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                NavigationRow(title: "Language", systemImage: "globe",
                              detail: AppLanguage.currentName())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Transcription

    private var transcriptionSection: some View {
        SectionCard(title: Text("Transcription"),
                    footer: Text("Calls are transcribed on this \(ThisDevice.model). Nothing is uploaded.")) {
            NavigationLink {
                TranscriptionView()
            } label: {
                NavigationRow(title: "On-Device Transcription", systemImage: "text.bubble")
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - About

    private var aboutSection: some View {
        SectionCard(title: Text("About")) {
            HStack(spacing: Space.s) {
                Image("AriaLogo")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: ComponentSize.avatarList, height: ComponentSize.avatarList)
                    .clipShape(.rect(cornerRadius: Radius.chip, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.hairline) {
                    Text("Aria")
                        .ariaFont(.title)
                        .foregroundStyle(AriaColor.onSurface)
                    Text("Version \(AppVersion.current)")
                        .ariaFont(.bodySmall)
                        .foregroundStyle(AriaColor.onSurfaceVariant)
                }
                Spacer()
            }
            .padding(.vertical, Space.s)
            .accessibilityElement(children: .combine)
            RowDivider()
            Link(destination: AboutLinks.website) {
                NavigationRow(title: "Website", systemImage: "safari")
            }
            .buttonStyle(.plain)
            RowDivider()
            Link(destination: AboutLinks.acknowledgements) {
                NavigationRow(title: "Acknowledgements", systemImage: "doc.text")
            }
            .buttonStyle(.plain)
        }
    }
}

#Preview {
    SettingsView()
        .environmentObject(SipEngineManager.shared)
}
