import SwiftUI

extension CallingAccount {
    func connection(_ primaryState: ConnectionState, online: Bool) -> ConnectionState {
        guard online else { return .offline }
        if primary { return primaryState }
        switch status {
        case .connected: return .registered
        case .connecting: return .connecting
        case .offline: return .offline
        }
    }
}

/// Replaces the connection chip only when there's a choice. The number, connection
/// and disclosure all fit in the same footprint as the single-account header.
struct OutgoingLineButton: View {
    @ObservedObject private var lines = PhoneLines.shared
    @EnvironmentObject private var sip: SipEngineManager
    @ObservedObject private var selfService = SelfService.shared
    @State private var showing = false

    var body: some View {
        let accounts = lines.snapshot
        if accounts.multiple, let selected = accounts.outgoing {
            let state = selected.connection(sip.connectionState, online: sip.isNetworkAvailable)
            let label = accounts.shortLabel(selected)
            Button { showing = true } label: {
                HStack(spacing: Space.xs) {
                    Image(systemName: "circle.fill")
                        .font(.caption2)
                        .imageScale(.small)
                        .foregroundStyle(state.statusColor)
                    Text("From \(label)")
                        .ariaFont(.label)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                    if selected.primary, selfService.doNotDisturb == true { Image(systemName: "moon.fill") }
                    if selected.primary, selfService.isForwardingAll { Image(systemName: "arrowshape.turn.up.right.fill") }
                    ViewThatFits(in: .horizontal) {
                        Text(state.label).ariaFont(.label).fixedSize().foregroundStyle(AriaColor.onSurfaceVariant)
                        Color.clear.frame(width: 0, height: 0)
                    }
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                }
                .foregroundStyle(AriaColor.onSurface)
                .padding(.horizontal, Space.m)
                .frame(minHeight: ComponentSize.iconButton - Space.xs)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .frame(minHeight: ComponentSize.iconButton)
            .accessibilityLabel(Text("From \(selected.address)"))
            .accessibilityValue(Text(state.label))
            .accessibilityHint(Text("Outgoing calls"))
            .accessibilityIdentifier("dialer.outgoing")
            .sheet(isPresented: $showing) {
                NavigationStack {
                    ScrollView {
                        CallingLineChoices(managing: false) { showing = false }
                            .padding(.horizontal, Space.screenMargin)
                            .padding(.vertical, Space.s)
                            .readableWidth()
                    }
                    .background(AriaColor.background)
                    .navigationTitle("Outgoing calls")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel", systemImage: "xmark") { showing = false }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
    }
}

struct CallingLineChoices: View {
    let managing: Bool
    var didSelect: () -> Void = {}
    @ObservedObject private var lines = PhoneLines.shared
    @EnvironmentObject private var sip: SipEngineManager
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var removing: CallingAccount?
    @State private var problem: String?

    var body: some View {
        let accounts = lines.snapshot
        SectionCard(
            title: managing ? Text("Outgoing calls") : nil,
            footer: Text("All connected lines can ring. Choose which line to use for new calls.")
        ) {
            ForEach(accounts.lines) { line in
                if line.id != accounts.lines.first?.id { RowDivider() }
                HStack(spacing: Space.xs) {
                    choice(line, selected: accounts.outboundID == line.route)
                    if managing, !line.primary {
                        Menu {
                            Button("Reconnect", systemImage: "arrow.clockwise") {
                                lines.line(line.id)?.refresh(networkChanged: true)
                            }
                            Button("Remove account", systemImage: "minus.circle", role: .destructive) {
                                removing = line
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.body.weight(.medium))
                                .frame(width: 44, height: 44)
                                .contentShape(.circle)
                        }
                        .accessibilityLabel(Text(line.address))
                        .accessibilityIdentifier("account.options.\(line.number)")
                    }
                }
            }
            if let problem { Banner(message: .error(problem)) }
        }
        .alert("Remove account", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { line in
            Button("Cancel", role: .cancel) {}
            Button("Remove account", role: .destructive) {
                do { try lines.remove(line.id); problem = nil }
                catch { problem = error.localizedDescription }
            }
        } message: { line in
            Text("Remove \(line.address) from this phone? Calls to this line will stop ringing here. Your other lines will stay connected.")
        }
    }

    private func choice(_ line: CallingAccount, selected: Bool) -> some View {
        let state = line.connection(sip.connectionState, online: sip.isNetworkAvailable)
        return Button {
            lines.select(line.route)
            didSelect()
        } label: {
            HStack(spacing: Space.s) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? AriaColor.primary : AriaColor.outlineVariant)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(line.title)
                        .ariaFont(.title)
                        .foregroundStyle(AriaColor.onSurface)
                    Text(line.address.breakingAtDots)
                        .ariaFont(.bodySmall)
                        .foregroundStyle(AriaColor.onSurfaceVariant)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        .truncationMode(.middle)
                    HStack(spacing: Space.xs) {
                        Image(systemName: "circle.fill")
                            .font(.caption2)
                            .imageScale(.small)
                            .foregroundStyle(state.statusColor)
                            .accessibilityHidden(true)
                        Text(state.label).ariaFont(.label)
                    }
                    .foregroundStyle(AriaColor.onSurfaceVariant)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, Space.s)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("account.choose.\(line.number)")
    }
}
