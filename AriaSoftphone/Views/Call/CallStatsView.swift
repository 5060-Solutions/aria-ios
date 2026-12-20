import Network
import SwiftUI
import UIKit

// MARK: - Monitor

/// Reads `call_stats` about once a second while the call screen shows a
/// call with media, and watches which network the phone is on. The quality
/// indicator and the stats sheet both draw from it.
@MainActor
final class CallStatsMonitor: ObservableObject {
    @Published private(set) var stats: CallStats?
    @Published private(set) var network: CallNetworkKind?
    /// Mic gaps added over the last few seconds, for the drop-out hint.
    @Published private(set) var recentMicGaps: UInt64?
    /// The phone's own conditions, read with each poll: heat and Low Power
    /// Mode both slow the CPU that encodes and sends the audio.
    @Published private(set) var thermalState: ProcessInfo.ThermalState = .nominal
    @Published private(set) var lowPowerMode = false
    /// Heavy load reported within the last few seconds, for the busy hint.
    @Published private(set) var recentHeavyLoad = false

    private var micGaps = MicGapHistory()
    private var heavyLoad = HeavyLoadHold()

    /// Poll `callId` until the task is cancelled (the call ends, another
    /// call takes the screen, or the call screen goes away). Nil clears the
    /// stats and polls nothing.
    func run(callId: String?) async {
        // Nothing from the previous call carries over.
        stats = nil
        network = nil
        micGaps.reset()
        recentMicGaps = nil
        heavyLoad.reset()
        recentHeavyLoad = false
        guard let callId else { return }
        // This run's own monitor: when calls swap, the old run's cleanup
        // cancels only its own.
        let pathMonitor = startNetwork()
        defer { pathMonitor.cancel() }
        while !Task.isCancelled {
            // Off the main actor: the read takes the engine's call lock,
            // which signaling can hold for a moment.
            let next = await Task.detached(priority: .userInitiated) {
                Self.read(callId: callId)
            }.value
            guard !Task.isCancelled else { break }
            readDevice()
            if let next {
                micGaps.record(next.micGaps, at: Date())
                if micGaps.recent != recentMicGaps { recentMicGaps = micGaps.recent }
                let busy = heavyLoad.record(next.heavyLoad, at: Date())
                if busy != recentHeavyLoad { recentHeavyLoad = busy }
            }
            // Published every read, changed or not: the sheet's duration
            // ticks with it.
            stats = next
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func readDevice() {
        let info = ProcessInfo.processInfo
        if info.thermalState != thermalState { thermalState = info.thermalState }
        if info.isLowPowerModeEnabled != lowPowerMode { lowPowerMode = info.isLowPowerModeEnabled }
    }

    nonisolated private static func read(callId: String) -> CallStats? {
        #if DEBUG
        if FixtureMode.isActive { return CallStats.fixture(callId: callId) }
        #endif
        return SipEngineManager.shared.callStats(callId: callId)
    }

    private func startNetwork() -> NWPathMonitor {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let kind = CallNetworkKind(
                isSatisfied: path.status == .satisfied,
                wifi: path.usesInterfaceType(.wifi),
                cellular: path.usesInterfaceType(.cellular),
                wired: path.usesInterfaceType(.wiredEthernet)
            )
            Task { @MainActor in
                if self?.network != kind { self?.network = kind }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.5060.aria.call-stats-network"))
        return monitor
    }
}

extension CallQuality {
    /// Green, amber, red; a dim white while there is nothing to judge.
    var indicatorColor: Color {
        switch self {
        case .good: return AriaColor.success
        case .fair: return AriaColor.warning
        case .poor: return AriaColor.error
        case .unknown: return .white.opacity(0.6)
        }
    }
}

// MARK: - Indicator

/// The call screen's quality capsule: signal bars colored by the rating and
/// its name. Tapping it opens the stats.
struct CallQualityIndicator: View {
    let quality: CallQuality
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text(CallStatsReport.label(for: quality))
            } icon: {
                Image(systemName: "cellularbars", variableValue: CallStatsReport.barValue(for: quality))
                    .foregroundStyle(quality.indicatorColor)
            }
            .labelStyle(CompactLabelStyle())
            .ariaFont(.label)
            .lineLimit(1)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundStyle(.white)
            .padding(.horizontal, Space.s)
            .frame(minHeight: ComponentSize.iconButton - Space.xs)
            .glassEffect(CallView.topBarGlass.interactive(), in: .capsule)
            // A 44 pt target around the slimmer capsule.
            .frame(minHeight: ComponentSize.iconButton)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(CallStatsReport.accessibilityLabel(for: quality)))
        .accessibilityHint(Text("Shows call quality details"))
        .accessibilityIdentifier("call.quality")
    }
}

// MARK: - Sheet

/// Live call statistics, refreshed every second: a sheet on an iPhone, a
/// popover from the quality capsule on an iPad.
struct CallStatsSheet: View {
    @ObservedObject var monitor: CallStatsMonitor
    /// The call these stats are for, for its duration.
    let call: ActiveCall?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var banner: BannerMessage?

    static let popoverWidth: CGFloat = 420
    static let popoverHeight: CGFloat = 680

    var body: some View {
        NavigationStack {
            // Redrawn with every read, once a second: the duration ticks with
            // the stats.
            content(report)
            .background(AriaColor.background)
            .navigationTitle("Call Stats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .safeAreaBar(edge: .bottom) {
                AriaButton("Copy stats", systemImage: "doc.on.doc", kind: .prominent,
                           size: .primary, fullWidth: true) {
                    copy()
                }
                .disabled(monitor.stats == nil)
                .padding(.horizontal, Space.screenMargin)
                .padding(.vertical, Space.s)
                .accessibilityIdentifier("callStats.copy")
            }
        }
        .banner($banner)
        .frame(idealWidth: Self.popoverWidth, idealHeight: Self.popoverHeight)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(AriaColor.background)
        // Dark, as the call screen is, as a sheet or as a popover.
        .environment(\.colorScheme, .dark)
    }

    private var report: CallStatsReport? {
        monitor.stats.map {
            CallStatsReport(stats: $0, network: monitor.network,
                            duration: call?.isConnected == true ? call?.duration : nil,
                            recentMicGaps: monitor.recentMicGaps,
                            thermalState: monitor.thermalState, lowPowerMode: monitor.lowPowerMode,
                            recentHeavyLoad: monitor.recentHeavyLoad)
        }
    }

    @ViewBuilder
    private func content(_ report: CallStatsReport?) -> some View {
        ScrollView {
            VStack(spacing: Space.sectionGap) {
                if let report {
                    if !report.hints.isEmpty {
                        hints(report.hints)
                    }
                    SectionCard(footer: Text("Measured on this device. How your audio reaches the other side is not measured.")) {
                        ForEach(Array(report.rows.enumerated()), id: \.element.id) { index, row in
                            SectionRow(title: Text(row.title), systemImage: row.systemImage,
                                       showsDivider: index < report.rows.count - 1) {
                                value(row)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("callStats.\(row.id.rawValue)")
                        }
                    }
                } else {
                    ContentUnavailableView("Waiting for audio", systemImage: "waveform",
                                           description: Text("Stats appear once the call's audio starts."))
                        .padding(.top, Space.xxl)
                }
            }
            .padding(.horizontal, Space.screenMargin)
            .padding(.top, Space.xs)
            .padding(.bottom, Space.xl)
        }
        .scrollEdgeEffectStyle(.hard, for: .bottom)
    }

    private func hints(_ hints: [CallStatsReport.Hint]) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            ForEach(hints, id: \.self) { hint in
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Image(systemName: hint.systemImage)
                        .foregroundStyle(AriaColor.warning)
                        .accessibilityHidden(true)
                    Text(hint.message)
                        .ariaFont(.bodySmall)
                        .foregroundStyle(AriaColor.onSurface)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(Space.m)
        .background(AriaColor.warningContainer.opacity(0.35), in: .rect(cornerRadius: Radius.card, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("callStats.hints")
    }

    private func value(_ row: CallStatsReport.Row) -> some View {
        Text(row.value)
            .monospacedDigit()
            // A row can contain both recent and whole-call measurements.
            .lineLimit(nil)
            .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 0 : Space.xs)
            .foregroundStyle(row.isWarning ? AriaColor.warning : AriaColor.onSurfaceVariant)
    }

    private func copy() {
        guard let report else { return }
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        UIPasteboard.general.string = report.copyText(at: Date(), appVersion: version)
        banner = .success(String(localized: "Stats copied"))
    }
}
