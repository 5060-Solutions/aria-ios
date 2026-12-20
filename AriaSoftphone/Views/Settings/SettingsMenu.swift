import Foundation

/// Search the labels of settings the user can actually open. Account values,
/// directory entries, phone numbers and transcripts never enter this index.
struct SettingsMenu {
    enum Page: String {
        case account, calling, audio, watch, security, appearance, advanced, about

        var icon: String {
            switch self {
            case .account: "person.crop.circle"
            case .calling: "phone.fill"
            case .audio: "waveform"
            case .watch: "applewatch"
            case .security: "lock.fill"
            case .appearance: "paintpalette"
            case .advanced: "slider.horizontal.3"
            case .about: "info.circle"
            }
        }
    }

    /// The same destination can be reached via a menu or a search result.
    /// Some rows lead to another screen, others scroll to a section.
    enum Target: Hashable {
        case photo, addAccount, outgoing, signOut, video, calling, handoff, hold, verification, language
        case codecs, diagnostics, forwarding, recordings, transcription
    }

    struct Route: Hashable {
        let page: Page
        var target: Target?
    }

    struct Result: Identifiable {
        let route: Route
        let title: String
        let detail: String?
        var id: Page { route.page }
    }

    private struct Item {
        let title: String
        let target: Target?
        let aliases: [String]

        init(_ title: String.LocalizationValue, _ target: Target? = nil, aliases: [String] = []) {
            self.title = String(localized: title)
            self.target = target
            self.aliases = aliases
        }
    }

    private struct Group {
        let page: Page
        let title: String
        let items: [Item]
    }

    private var groups: [Group] = []

    init(hasAccount: Bool, canEditPhoto: Bool, hasWatch: Bool, hasHold: Bool, hasTranscription: Bool,
         multiple: Bool = false) {
        func add(_ page: Page, _ title: String.LocalizationValue, _ items: [Item?]) {
            groups.append(Group(page: page, title: String(localized: title), items: items.compactMap { $0 }))
        }
        add(.account, multiple ? "Accounts" : "Account", [
            hasAccount ? Item("Add account", .addAccount, aliases: ["QR", String(localized: "Enter Manually"),
                                                                    String(localized: "Open Setup Link")]) : nil,
            multiple ? Item("Outgoing calls", .outgoing, aliases: [String(localized: "Remove account")]) : nil,
            hasAccount && canEditPhoto ? Item("Your Photo", .photo) : nil,
            hasAccount ? Item("Server") : nil,
            hasAccount ? Item("SIP transport", aliases: ["TLS", "UDP", "TCP"]) : nil,
            hasAccount ? nil : Item("Scan Setup Code", aliases: ["QR", String(localized: "Sign In")]),
            hasAccount ? Item("Reconnect") : nil,
            hasAccount ? Item("Sign Out", .signOut) : nil
        ])
        if hasAccount {
            add(.calling, "Calls & video", [
                Item("Allow video calls", .video, aliases: [String(localized: "Camera")]),
                Item("Do Not Disturb", .calling, aliases: ["DND"]),
                Item("Call Forwarding", .forwarding),
                Item("Call handoff", .handoff, aliases: [String(localized: "Use Bluetooth"),
                    String(localized: "Suggest Nearby Calls"), String(localized: "Move Call When I Leave")]),
                hasHold ? Item("Hold for me", .hold, aliases: [String(localized: "When they pick up")]) : nil,
                Item("Show caller verification", .verification)
            ])
        }
        if hasAccount || hasTranscription {
            let title: String.LocalizationValue = hasAccount
                ? (hasTranscription ? "Recording & transcription" : "Audio & recording")
                : "Transcription"
            add(.audio, title, [
                hasAccount ? Item("Recordings", .recordings) : nil,
                hasAccount ? Item("Recording Tone", aliases: [String(localized: "Repeat Tone")]) : nil,
                hasAccount ? Item("Voicemail Badge on App Icon") : nil,
                hasTranscription ? Item("On-Device Transcription", .transcription, aliases: [
                    String(localized: "Transcripts"), String(localized: "Models"), String(localized: "Summaries"),
                    String(localized: "Transcribe My Calls"), String(localized: "Download")
                ]) : nil
            ])
        }
        if hasAccount && hasWatch {
            add(.watch, "Apple Watch", [Item("Set Up Watches Automatically")])
        }
        add(.security, "Security", [
            Item("App Lock", aliases: ["Face ID", "Touch ID", String(localized: "Auto-Lock")]),
            hasAccount ? Item("Require Encryption", aliases: ["SRTP"]) : nil
        ])
        add(.appearance, "Appearance & language", [
            Item("Theme", aliases: [String(localized: "Light"), String(localized: "Dark"), String(localized: "System")]),
            Item("Language", .language, aliases: ["Deutsch", "English", "Español", "Français"])
        ])
        if hasAccount {
            add(.advanced, "Advanced", [
                Item("Codecs", .codecs, aliases: CodecPreferences.standard.entries.map { CodecPreferences.name($0.codec) }),
                Item("Connection & Diagnostics", .diagnostics)
            ])
        }
        add(.about, "About", [Item("Version"), Item("Website"), Item("Acknowledgements")])
    }

    var pages: [Page] { groups.map(\.page) }

    func title(_ page: Page) -> String? {
        groups.first { $0.page == page }?.title
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .replacingOccurrences(of: "g.", with: "g")
    }

    /// One match per page. Prefer the page title, then look for all
    /// remaining words within a single setting and one of its aliases.
    func results(for query: String) -> [Result] {
        let words = Self.normalized(query).split(whereSeparator: \.isWhitespace).map(String.init)
        var pages: [Result] = []
        var rows: [Result] = []
        for group in groups {
            let title = Self.normalized(group.title)
            let remaining = words.filter { !title.contains($0) }
            if remaining.isEmpty {
                pages.append(Result(route: Route(page: group.page), title: group.title, detail: nil))
                continue
            }
            if let item = group.items.first(where: { item in
                let label = Self.normalized(item.title)
                let terms = remaining.filter { !label.contains($0) }
                return terms.isEmpty || item.aliases.contains { alias in
                    let candidate = Self.normalized(alias)
                    return terms.allSatisfy { candidate.contains($0) }
                }
            }) {
                rows.append(Result(route: Route(page: group.page, target: item.target),
                                   title: item.title, detail: group.title))
            }
        }
        return pages + rows
    }
}
