import AriaKit
import SwiftUI

/// Recent calls (DESIGN.md §5 History): All / Missed, grouped by day, with
/// call-back and delete swipes and an info button that zooms into the call.
struct HistoryView: View {
    @EnvironmentObject var callManager: CallManager
    @ObservedObject private var history = CallHistoryStore.shared
    @State private var filter = HistoryFilter.all
    @State private var showClearConfirmation = false
    @State private var path: [UUID] = []
    /// The call in the detail pane at regular width.
    @State private var selected: UUID?
    @State private var banner: BannerMessage?
    @Namespace private var zoom
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        NavigationStack(path: $path) {
            GeometryReader { proxy in
                if ListDetailLayout.isSplit(width: proxy.size.width, sizeClass: horizontalSizeClass) {
                    HStack(spacing: 0) {
                        listColumn(isSplit: true)
                            .frame(width: ListDetailLayout.listWidth(for: proxy.size.width))
                        Divider()
                        detailPane
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    listColumn(isSplit: false)
                }
            }
            .background(AriaColor.background)
            .navigationTitle("History")
            .toolbar {
                if !history.records.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Clear History", systemImage: "trash", role: .destructive) {
                                showClearConfirmation = true
                            }
                        } label: {
                            Label("More", systemImage: "ellipsis")
                        }
                    }
                }
            }
            .confirmationDialog("Clear all call history?", isPresented: $showClearConfirmation,
                                titleVisibility: .visible) {
                Button("Clear History", role: .destructive) { history.clear() }
            }
            .navigationDestination(for: UUID.self) { id in
                if let record = history.records.first(where: { $0.id == id }) {
                    CallDetailView(record: record) { call(record) }
                        .navigationBarTitleDisplayMode(.inline)
                        .navigationTransition(.zoom(sourceID: id, in: zoom))
                }
            }
            .banner($banner)
            .onAppear { LocalNotifications.clearMissedCalls() }
        }
    }

    private var sections: [HistoryGrouping.Section] {
        HistoryGrouping.sections(filter.apply(history.records))
    }

    /// The call in the pane: the one chosen while it is still listed, else
    /// the newest, so a deleted or filtered-out call never leaves it blank.
    private var shownId: UUID? {
        ListDetailLayout.selection(keeping: selected, in: sections.flatMap { $0.records.map(\.id) })
    }

    /// The filter over the list (or its empty state), in both layouts.
    private func listColumn(isSplit: Bool) -> some View {
        let sections = self.sections
        return Group {
            if sections.isEmpty {
                emptyState
            } else {
                List {
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.records) { record in
                                row(record, isSplit: isSplit)
                            }
                        } header: {
                            Text(section.title)
                                .ariaFont(.label)
                                .textCase(.uppercase)
                                .foregroundStyle(AriaColor.onSurfaceVariant)
                                .accessibilityAddTraits(.isHeader)
                        }
                    }
                }
                .ariaListStyle()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaBar(edge: .top) {
            Picker("Show", selection: $filter) {
                ForEach(HistoryFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, Space.screenMargin)
            .padding(.bottom, Space.xs)
        }
    }

    /// The chosen call, or a prompt to choose one.
    @ViewBuilder
    private var detailPane: some View {
        if let id = shownId, let record = history.records.first(where: { $0.id == id }) {
            CallDetailView(record: record, centersContent: true) { call(record) }
                .id(record.id)
        } else {
            EmptyState(systemImage: "phone.arrow.up.right", title: Text("No Call Selected"),
                       message: Text("Choose a call to see when it was and how it went."))
                .accessibilityIdentifier("history.noSelection")
        }
    }

    private func row(_ record: CallRecord, isSplit: Bool) -> some View {
        // Split, Info shows the call in the pane beside the list; otherwise
        // it zooms into it.
        let onInfo = isSplit ? { selected = record.id } : { path.append(record.id) }
        let isSelected = isSplit && shownId == record.id
        return CallHistoryRow(record: record, onCall: { call(record) }, onInfo: onInfo)
            .matchedTransitionSource(id: record.id, in: zoom)
            .ariaListRow(background: isSelected ? AriaColor.surfaceContainerHigh : AriaColor.surface)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if record.callbackURI != nil {
                    Button { call(record) } label: {
                        Label("Call Back", systemImage: "phone.fill")
                    }
                    .tint(AriaColor.answer)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button(role: .destructive) { history.remove(id: record.id) } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
    }

    @ViewBuilder
    private var emptyState: some View {
        switch filter {
        case .all:
            EmptyState(systemImage: "clock", title: Text("No Recent Calls"),
                       message: Text("Calls you make and receive appear here."))
        case .missed:
            EmptyState(systemImage: "phone.badge.checkmark", title: Text("No Missed Calls"),
                       message: Text("You're all caught up."))
        }
    }

    private func call(_ record: CallRecord) {
        guard let uri = record.callbackURI else { return }
        // An extension can exist in two companies. Return an incoming call on
        // its own line, without changing the dialer's selection for new calls.
        let line = record.direction == .inbound ? record.lineID : PhoneLines.shared.snapshot.outboundID
        switch callManager.startOutgoingCall(uri: uri, lineID: line) {
        case .placed: break
        case .emergencyHandoff:
            banner = .info(String(localized: "Emergency calls are placed by your phone, not over Aria."))
        case .refused:
            banner = .error(String(localized: "Can't place another call right now."))
        }
    }
}

extension CallHistoryStore {
    /// Remove one record (a swipe-to-delete).
    func remove(id: UUID) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        remove(atOffsets: IndexSet(integer: index))
    }
}

// MARK: - Filter and grouping

enum HistoryFilter: String, CaseIterable, Identifiable {
    case all, missed

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .all: return "All"
        case .missed: return "Missed"
        }
    }

    func apply(_ records: [CallRecord]) -> [CallRecord] {
        switch self {
        case .all: return records
        case .missed: return records.filter(\.isMissed)
        }
    }
}

enum HistoryGrouping {
    struct Section: Identifiable, Equatable {
        var id: Date { day }
        let day: Date
        let title: String
        let records: [CallRecord]
    }

    /// Records (newest first) grouped by calendar day: "Today",
    /// "Yesterday", the weekday within the last week, then the date.
    static func sections(_ records: [CallRecord], now: Date = Date(),
                         calendar: Calendar = .current) -> [Section] {
        var order: [Date] = []
        var byDay: [Date: [CallRecord]] = [:]
        for record in records {
            let day = calendar.startOfDay(for: record.startedAt)
            if byDay[day] == nil { order.append(day) }
            byDay[day, default: []].append(record)
        }
        return order.map { day in
            Section(day: day, title: title(for: day, now: now, calendar: calendar), records: byDay[day] ?? [])
        }
    }

    /// `day` is the start of a day in `calendar`'s time zone, so the title is
    /// written in that zone and calendar too: bucketing and the label agree.
    private static func style(_ style: Date.FormatStyle, _ calendar: Calendar) -> Date.FormatStyle {
        var style = style
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return style
    }

    static func title(for day: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return String(localized: "Today") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) {
            return String(localized: "Yesterday")
        }
        let today = calendar.startOfDay(for: now)
        if let days = calendar.dateComponents([.day], from: day, to: today).day, days < 7 {
            return day.formatted(style(.dateTime.weekday(.wide), calendar))
        }
        return day.formatted(style(.dateTime.month(.wide).day().year(), calendar))
    }
}

// MARK: - Row

struct CallHistoryRow: View {
    @ObservedObject private var defaultCountry = DefaultCountry.shared
    @ObservedObject private var directory = CompanyDirectory.shared
    @AppStorage(CallerVerificationSetting.key) private var showVerification = false
    let record: CallRecord
    @ObservedObject private var lines = PhoneLines.shared
    let onCall: () -> Void
    let onInfo: () -> Void

    var body: some View {
        AriaListRow(
            title: Text(record.shownName ?? DialFormatter.format(record.visibleNumber ?? "", country: defaultCountry.country)),
            subtitle: subtitle,
            subtitleLineLimit: nil,
            titleColor: record.isMissed ? AriaColor.error : AriaColor.onSurface
        ) {
            CallerAvatar(uri: record.lineID == nil ? (record.visibleNumber ?? "") : "", name: record.avatarName)
        } trailing: {
            HStack(spacing: Space.xxs) {
                Text(record.startedAt, format: .dateTime.hour().minute())
                    .ariaFont(.bodySmall)
                    .foregroundStyle(AriaColor.onSurfaceVariant)
                    .monospacedDigit()
                Button(action: onInfo) {
                    Image(systemName: "info.circle")
                        .font(.title3)
                        .foregroundStyle(AriaColor.primary)
                        .frame(width: ComponentSize.iconButton, height: ComponentSize.iconButton)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Details for \(record.displayName)"))
            }
        }
        .contentShape(.rect)
        .onTapGesture(perform: record.callbackURI == nil ? onInfo : onCall)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier(record.callbackURI == nil ? "history.unavailable" : "history.callable")
        .accessibilityHint(record.callbackURI == nil ? Text("Details") : Text("Calls \(record.displayName)"))
        .accessibilityAction(named: Text("Details"), onInfo)
    }

    private var verificationSuffix: String {
        record.shownVerification(enabled: showVerification).map { " · \($0.label)" } ?? ""
    }

    private var subtitle: Text {
        let accounts = lines.snapshot
        let label = record.direction == .inbound
            ? accounts.incomingLabel(for: record.lineID)
            : accounts.lines.first { accounts.multiple && $0.route == record.lineID }.map(accounts.shortLabel)
        let suffix = label.map { " · " + $0 } ?? ""
        return Text("\(Image(systemName: record.directionSymbol)) \(record.summary)\(suffix)\(verificationSuffix)")
            .foregroundStyle(record.isMissed ? AriaColor.error : AriaColor.onSurfaceVariant)
    }
}

extension CallRecord {
    /// The verdict for the history lines, nil while the setting is off.
    func shownVerification(enabled: Bool) -> CallerVerification.Badge? {
        CallerVerificationSetting.badge(for: callerVerification, enabled: enabled)
    }

    var directionSymbol: String {
        switch direction {
        case .inbound:
            return outcome == .answered || outcome == .transferred || outcome == .answeredElsewhere
                ? "phone.arrow.down.left" : "phone.down"
        case .outbound:
            return "phone.arrow.up.right"
        }
    }

    /// "Outgoing · 12:34", "Missed", "Declined".
    var summary: String {
        let length = CallClock.format(duration)
        switch outcome {
        case .answered:
            let label = direction == .inbound ? String(localized: "Incoming") : String(localized: "Outgoing")
            return "\(label) · \(length)"
        case .transferred: return String(localized: "Transferred") + " · \(length)"
        case .answeredElsewhere: return String(localized: "Answered elsewhere")
        case .missed:
            return isMissedOnAnotherCall ? String(localized: "Missed while on another call") : String(localized: "Missed")
        case .rejected: return String(localized: "Declined")
        case .cancelled: return String(localized: "Cancelled")
        case .heldForYou: return String(localized: "Holding for you")
        case .failed: return direction == .inbound ? String(localized: "Missed") : String(localized: "Failed")
        }
    }
}

// MARK: - Detail

/// One call: who, when, how it went, and Call back.
struct CallDetailView: View {
    @ObservedObject private var defaultCountry = DefaultCountry.shared
    @ObservedObject private var directory = CompanyDirectory.shared
    @AppStorage(CallerVerificationSetting.key) private var showVerification = false
    let record: CallRecord
    @ObservedObject private var lines = PhoneLines.shared
    /// In the pane beside the list: centred in it, at a readable width.
    var centersContent = false
    let onCall: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: Space.sectionGap) {
                VStack(spacing: Space.s) {
                    CallerAvatar(uri: record.lineID == nil ? (record.visibleNumber ?? "") : "", name: record.avatarName, size: ComponentSize.avatarCall)
                    Text(record.shownName ?? record.displayName)
                        .ariaFont(.headline)
                        .foregroundStyle(AriaColor.onSurface)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("history.detail.title")
                    if record.shownName != nil, let number = record.visibleNumber {
                        Text(DialFormatter.format(number, country: defaultCountry.country))
                            .ariaFont(.bodySmall)
                            .foregroundStyle(AriaColor.onSurfaceVariant)
                    }
                }
                .padding(.top, Space.l)

                if record.callbackURI != nil {
                    AriaButton("Call", systemImage: "phone.fill", kind: .prominent, size: .primary,
                               fullWidth: true, action: onCall)
                        .accessibilityIdentifier("history.detail.call")
                }

                SectionCard(title: Text("Call")) {
                    if let label = record.direction == .inbound
                        ? lines.snapshot.incomingLabel(for: record.lineID)
                        : lines.snapshot.outgoingLabel(for: record.lineID) {
                        (record.direction == .outbound ? Text("From \(label)") : Text("On \(label)"))
                            .ariaFont(.bodySmall)
                            .foregroundStyle(AriaColor.onSurfaceVariant)
                            .padding(.vertical, Space.s)
                        RowDivider()
                    }
                    SectionRow(title: Text("Date"), systemImage: "calendar") {
                        Text(record.startedAt, format: .dateTime.month().day().year().hour().minute())
                    }
                    if let badge = record.shownVerification(enabled: showVerification) {
                        SectionRow(title: Text("Caller ID"), systemImage: badge.systemImage) {
                            Text(badge.label).accessibilityIdentifier("history.detail.verification")
                        }
                    }
                    SectionRow(title: Text("Type"), systemImage: record.directionSymbol) {
                        Text(record.direction == .inbound ? "Incoming" : "Outgoing")
                    }
                    SectionRow(title: Text("Result"), systemImage: "info.circle",
                               showsDivider: record.duration > 0) {
                        Text(record.summary.components(separatedBy: " · ").first ?? record.summary)
                            .foregroundStyle(record.isMissed ? AriaColor.error : AriaColor.onSurfaceVariant)
                    }
                    if record.duration > 0 {
                        SectionRow(title: Text("Duration"), systemImage: "timer", showsDivider: false) {
                            Text(CallClock.format(record.duration)).monospacedDigit()
                        }
                    }
                }
            }
            .padding(.horizontal, Space.screenMargin)
            .padding(.bottom, Space.xl)
            .frame(maxWidth: centersContent ? ListDetailLayout.detailMaxWidth : nil)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(centersContent ? ListDetailLayout.detailAnchor : nil, for: .alignment)
        .background(AriaColor.background)
    }
}
