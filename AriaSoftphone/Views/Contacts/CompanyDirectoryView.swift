import AriaKit
import SwiftUI

// MARK: - Avatar with a directory photo

/// An avatar for a number: the company directory's photo when the number is
/// a colleague's (and no personal contact has it), else initials.
struct CallerAvatar: View {
    let uri: String
    let name: String
    var size: CGFloat = ComponentSize.avatarList
    var onGlass = false
    @ObservedObject private var directory = CompanyDirectory.shared
    @State private var photo: Data?

    private var photoSize: DirectoryPhotoSize { size > 48 ? .large : .medium }

    /// Changes when the entry's photo does, so the task asks again.
    private var photoKey: String {
        let entry = directory.photoEntry(for: uri)
        return "\(uri)|\(entry?.photo?.etag ?? "-")|\(directory.photoGeneration)"
    }

    var body: some View {
        Avatar(name: name, imageData: photo ?? directory.cachedPhoto(for: uri, size: photoSize),
               size: size, onGlass: onGlass)
            .task(id: photoKey) {
                photo = await directory.photo(for: uri, size: photoSize)
            }
    }
}

/// An avatar for a directory entry.
struct DirectoryAvatar: View {
    let entry: DirectoryEntry
    var size: CGFloat = ComponentSize.avatarList
    @ObservedObject private var directory = CompanyDirectory.shared
    @State private var photo: Data?

    private var photoSize: DirectoryPhotoSize { size > 48 ? .large : .medium }

    var body: some View {
        Group {
            if entry.isPerson {
                Avatar(name: entry.displayName,
                       imageData: photo ?? directory.store.cachedPhoto(for: entry, size: photoSize), size: size)
            } else {
                Image(systemName: DirectoryList.groupSymbol(entry.kind))
                    .font(.system(size: size * 0.42))
                    .foregroundStyle(AriaColor.onSurfaceVariant)
                    .frame(width: size, height: size)
                    .background(Circle().fill(AriaColor.surfaceContainerHigh))
                    .accessibilityHidden(true)
            }
        }
        .task(id: "\(entry.extensionId)|\(entry.photo?.etag ?? "-")|\(directory.photoGeneration)") {
            guard entry.photo != nil else { return }
            photo = await directory.photo(of: entry, size: photoSize)
        }
    }
}

// MARK: - Lists

/// The Company list's sections and texts, apart from the view.
enum DirectoryList {
    struct Sections: Equatable {
        let people: [DirectoryEntry]
        let groups: [DirectoryEntry]
        var isEmpty: Bool { people.isEmpty && groups.isEmpty }
    }

    /// People A–Z by name, then the groups by number, both filtered by
    /// `query`.
    static func sections(_ entries: [DirectoryEntry], query: String) -> Sections {
        let found = DirectorySearch.filter(entries, query: query)
        return Sections(
            people: found.filter(\.isPerson)
                .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending },
            groups: found.filter { !$0.isPerson }
        )
    }

    /// "Ext 1001 · Engineer, Research": the extension, then what the person
    /// does, as much as is known.
    static func subtitle(_ entry: DirectoryEntry) -> String {
        let role = [entry.title, entry.department].compactMap { $0 }.joined(separator: ", ")
        let ext = String(localized: "Ext \(entry.number)")
        if entry.isPerson {
            return role.isEmpty ? ext : "\(ext) · \(role)"
        }
        return "\(ext) · \(kindName(entry.kind))"
    }

    static func kindName(_ kind: DirectoryEntry.Kind) -> String {
        switch kind {
        case .person: return String(localized: "Person")
        case .ringGroup: return String(localized: "Ring group")
        case .queue: return String(localized: "Queue")
        case .conference: return String(localized: "Conference")
        case .other: return String(localized: "Group")
        }
    }

    static func groupSymbol(_ kind: DirectoryEntry.Kind) -> String {
        switch kind {
        case .queue: return "person.3.sequence.fill"
        case .conference: return "person.wave.2.fill"
        default: return "person.3.fill"
        }
    }

    /// The number to text a colleague at: their first company number, when
    /// it is a phone number.
    static func textableNumber(_ entry: DirectoryEntry) -> String? {
        entry.numbers.lazy.compactMap { MessageNumber.e164($0) }.first
    }
}

/// The Contacts tab's Company list: everyone in the directory and the
/// groups that can be called, searchable, with one-tap call and text.
struct CompanyDirectoryList: View {
    @ObservedObject private var directory = CompanyDirectory.shared
    @ObservedObject private var messaging = MessagingService.shared
    @Binding var searchText: String
    let onCall: (String) -> Void
    let onShow: (DirectoryEntry) -> Void

    var body: some View {
        let sections = DirectoryList.sections(directory.entries, query: searchText)
        List {
            if !sections.people.isEmpty {
                Section {
                    ForEach(sections.people) { entry in row(entry) }
                } header: {
                    header(Text("People"))
                }
            }
            if !sections.groups.isEmpty {
                Section {
                    ForEach(sections.groups) { entry in row(entry) }
                } header: {
                    header(Text("Groups"))
                }
            }
        }
        .ariaListStyle()
        .readableWidth()
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: Text("Name, number or department"))
        .refreshable { await directory.refresh() }
        .overlay {
            if sections.isEmpty, !searchText.isEmpty {
                EmptyState(systemImage: "magnifyingglass", title: Text("No Results"),
                           message: Text("No one matches “\(searchText)”."))
            }
        }
    }

    private func row(_ entry: DirectoryEntry) -> some View {
        DirectoryRow(entry: entry, canText: canText(entry), onCall: { onCall(entry.number) },
                     onText: { text(entry) })
            .contentShape(.rect)
            .onTapGesture { onShow(entry) }
            .accessibilityAction(named: Text("Show contact")) { onShow(entry) }
            .ariaListRow()
    }

    private func header(_ text: Text) -> some View {
        text
            .ariaFont(.label)
            .textCase(.uppercase)
            .foregroundStyle(AriaColor.onSurfaceVariant)
            .accessibilityAddTraits(.isHeader)
    }

    private func canText(_ entry: DirectoryEntry) -> Bool {
        !messaging.sendableInboxes.isEmpty && DirectoryList.textableNumber(entry) != nil
    }

    private func text(_ entry: DirectoryEntry) {
        guard let inbox = messaging.sendableInboxes.first, let number = DirectoryList.textableNumber(entry) else {
            return
        }
        // The tab bar follows `pendingThread` to Messages and opens it.
        messaging.pendingThread = MessagingService.ThreadKey(didId: inbox.didId, remoteNumber: number)
    }
}

struct DirectoryRow: View {
    let entry: DirectoryEntry
    var canText = false
    let onCall: () -> Void
    var onText: () -> Void = {}

    var body: some View {
        AriaListRow(title: Text(entry.displayName), subtitle: Text(DirectoryList.subtitle(entry))) {
            DirectoryAvatar(entry: entry)
        } trailing: {
            HStack(spacing: Space.xs) {
                if canText {
                    Button(action: onText) {
                        Image(systemName: "message.fill")
                            .font(.body)
                            .foregroundStyle(AriaColor.primary)
                            .frame(width: ComponentSize.iconButton, height: ComponentSize.iconButton)
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Message \(entry.displayName)"))
                }
                Button(action: onCall) {
                    Image(systemName: "phone.fill")
                        .font(.body)
                        .foregroundStyle(AriaColor.answer)
                        .frame(width: ComponentSize.iconButton, height: ComponentSize.iconButton)
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Call \(entry.displayName)"))
            }
        }
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Detail

struct DirectoryDetailView: View {
    @ObservedObject private var defaultCountry = DefaultCountry.shared
    let entry: DirectoryEntry
    let onCall: (String) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: Space.sectionGap) {
                VStack(spacing: Space.s) {
                    DirectoryAvatar(entry: entry, size: ComponentSize.avatarCall)
                    Text(entry.displayName)
                        .ariaFont(.headline)
                        .foregroundStyle(AriaColor.onSurface)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    let role = [entry.title, entry.department].compactMap { $0 }
                    if !role.isEmpty {
                        Text(role.joined(separator: " · "))
                            .ariaFont(.bodySmall)
                            .foregroundStyle(AriaColor.onSurfaceVariant)
                            .multilineTextAlignment(.center)
                    } else if !entry.isPerson {
                        Text(DirectoryList.kindName(entry.kind))
                            .ariaFont(.bodySmall)
                            .foregroundStyle(AriaColor.onSurfaceVariant)
                    }
                }
                .padding(.top, Space.l)

                SectionCard(title: Text("Numbers")) {
                    let all = [entry.number] + entry.numbers
                    ForEach(Array(all.enumerated()), id: \.offset) { index, number in
                        HStack(spacing: Space.s) {
                            VStack(alignment: .leading, spacing: Space.hairline) {
                                Text(index == 0 ? String(localized: "Extension") : String(localized: "Direct"))
                                    .ariaFont(.label)
                                    .foregroundStyle(AriaColor.onSurfaceVariant)
                                Text(DialFormatter.format(number, country: defaultCountry.country))
                                    .ariaFont(.body)
                                    .foregroundStyle(AriaColor.onSurface)
                                    .textSelection(.enabled)
                            }
                            Spacer(minLength: Space.xs)
                            Button { onCall(number) } label: {
                                Image(systemName: "phone.fill")
                                    .foregroundStyle(AriaColor.onPrimary)
                                    .frame(width: ComponentSize.iconButton, height: ComponentSize.iconButton)
                                    .glassEffect(.regular.tint(AriaColor.answer).interactive(), in: .circle)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("Call \(number)"))
                        }
                        .frame(minHeight: ComponentSize.row)
                        if index < all.count - 1 {
                            Divider().overlay(AriaColor.outlineVariant.opacity(0.6))
                        }
                    }
                }
            }
            .padding(.horizontal, Space.screenMargin)
            .padding(.bottom, Space.xl)
            .readableWidth()
        }
        .background(AriaColor.background)
        .navigationBarTitleDisplayMode(.inline)
    }
}
