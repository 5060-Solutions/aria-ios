import SwiftUI

// MARK: - Models

/// What the call screen's top bar shows about the media link: whether it
/// is encrypted. Its quality comes from `CallStatsMonitor`.
struct CallLinkStatus: Equatable {
    var encryption: CallEncryption = .unknown

    /// The link of `call`, from its last call-state event.
    @MainActor
    static func current(call: ActiveCall?) -> CallLinkStatus {
        guard let call else { return CallLinkStatus() }
        return CallLinkStatus(encryption: CallEncryption(call))
    }
}

/// Call durations: "03:29", "1:02:03".
enum CallClock {
    static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let (h, m, s) = (total / 3600, (total % 3600) / 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Background

/// The call screen's slowly drifting mesh, primary-dark to background. Still
/// under Reduce Motion.
struct CallBackground: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                mesh(at: 0)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 20)) { context in
                    mesh(at: context.date.timeIntervalSinceReferenceDate)
                }
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func mesh(at time: TimeInterval) -> some View {
        let a = Float(sin(time * 0.21)) * 0.08
        let b = Float(cos(time * 0.17)) * 0.07
        return MeshGradient(
            width: 3, height: 3,
            points: [
                [0, 0], [0.5 + a, 0], [1, 0],
                [0, 0.45 + b], [0.5 - a, 0.5 + b], [1, 0.4 - a],
                [0, 1], [0.5 + b, 1], [1, 1],
            ],
            colors: AriaColor.callMesh
        )
    }
}

// MARK: - Top bar

/// Icon and title with a tight gap, for chips.
struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Space.xxs + 2) {
            configuration.icon
            configuration.title
        }
    }
}

// MARK: - Recording badge

struct RecordingBadge: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: Space.xs) {
            Image(systemName: "record.circle")
                .symbolEffect(.pulse, isActive: !reduceMotion)
                .accessibilityHidden(true)
            Text("Recording")
                .ariaFont(.label)
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(AriaColor.tertiary)
        .padding(.horizontal, Space.s)
        .padding(.vertical, Space.xxs + 2)
        .glassEffect(.regular.tint(AriaColor.tertiary.opacity(0.18)), in: .capsule)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Other call

/// The call that is not on screen: held, or in progress while another rings.
/// Swap, Merge and End act on it.
struct OtherCallCard: View {
    let call: ActiveCall
    let canSwap: Bool
    let canMerge: Bool
    let onSwap: () -> Void
    let onMerge: () -> Void
    let onEnd: () -> Void
    /// Renames the call when the directory naming it arrives.
    @ObservedObject private var directory = CompanyDirectory.shared

    private var status: String {
        switch call.state {
        case .incoming: return call.isReturning ? ReturningCallLabel.status : String(localized: "Incoming call")
        case .connecting: return call.connectingStatus
        case .onHold: return String(localized: "On hold")
        case .connected:
            if call.isOnHold { return String(localized: "On hold") }
            return call.isRecovering ? String(localized: "Reconnecting…") : String(localized: "Active")
        case .ended: return String(localized: "Call ended")
        }
    }

    var body: some View {
        HStack(spacing: Space.s) {
            CallerAvatar(uri: call.lineID == nil ? (call.callbackURI ?? "") : "", name: call.avatarName, onGlass: true)
                .id(call.uuid)
            VStack(alignment: .leading, spacing: Space.hairline) {
                Text(call.shownName)
                    .ariaFont(.body)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                HStack(spacing: Space.xxs) {
                    if call.isOnHold {
                        Image(systemName: "pause.fill").imageScale(.small)
                    }
                    Text(status)
                    if let label = call.lineLabel {
                        (call.direction == .outbound ? Text("From \(label)") : Text("On \(label)")).lineLimit(1).truncationMode(.middle)
                    }
                }
                .ariaFont(.bodySmall)
                .foregroundStyle(.white.opacity(0.75))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityElement(children: .combine)

            if canSwap {
                iconButton("arrow.left.arrow.right", label: String(localized: "Swap"), action: onSwap)
            }
            if canMerge {
                iconButton("arrow.triangle.merge", label: String(localized: "Merge calls"), action: onMerge)
            }
            iconButton("phone.down.fill", label: String(localized: "End \(call.shownName)"),
                       tint: AriaColor.hangUp, action: onEnd)
        }
        .padding(.leading, Space.s)
        .padding(.trailing, Space.xs)
        .padding(.vertical, Space.xs)
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.card, style: .continuous))
    }

    private func iconButton(_ systemImage: String, label: String, tint: Color? = nil,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(.white)
                .frame(width: ComponentSize.iconButton, height: ComponentSize.iconButton)
                .glassEffect(.regular.tint(tint).interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - Keypad sheet

/// DTMF keys over the controls, with the digits sent so far. The sheet
/// covers the call screen's Hang-up, so it carries its own End call.
struct CallKeypadSheet: View {
    let onDigit: (String) -> Void
    let onEnd: () -> Void
    @State private var sent = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        GeometryReader { proxy in
            // The sheet's own room: the number and the End call row take
            // about 230 pt.
            let metrics = DialPadMetrics.fitting(
                width: proxy.size.width - 2 * Space.screenMargin,
                height: proxy.size.height - 230, rows: 4,
                typeScale: DialPadMetrics.typeScale(for: dynamicTypeSize),
                maxKey: DialPadMetrics.maxKeyCompact)
            sheetContent(metrics)
        }
        .presentationDetents([.height(600), .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(AriaColor.callBackdrop.opacity(0.55))
        .environment(\.colorScheme, .dark)
    }

    private func sheetContent(_ metrics: DialPadMetrics) -> some View {
        VStack(spacing: Space.m) {
            Text(sent.isEmpty ? " " : sent)
                .ariaFont(.display)
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.head)
                .minimumScaleFactor(0.5)
                .accessibilityLabel(Text("Sent"))
                .accessibilityValue(Text(sent))
                .padding(.horizontal, Space.screenMargin)

            Grid(horizontalSpacing: metrics.gapH, verticalSpacing: metrics.gapV) {
                ForEach(DialPadKey.rows, id: \.self) { row in
                    GridRow {
                        ForEach(row) { key in
                            DialKey(key: key, onDark: true) {
                                sent.append(key.digit)
                                onDigit(key.digit)
                            }
                        }
                    }
                }
            }

            // End call under the keys as on the call screen, Hide keypad
            // beside it.
            HStack(spacing: Space.s) {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: 1)
                    .accessibilityHidden(true)
                CallActionButton(role: .hangUp, accessibilityLabel: String(localized: "End call")) {
                    dismiss()
                    onEnd()
                }
                .accessibilityIdentifier("keypad.endCall")
                AriaButton("Hide keypad", kind: .plain) { dismiss() }
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("keypad.hide")
            }
            .padding(.horizontal, Space.screenMargin)
        }
        .padding(.top, Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .environment(\.dialPadMetrics, metrics)
    }
}
