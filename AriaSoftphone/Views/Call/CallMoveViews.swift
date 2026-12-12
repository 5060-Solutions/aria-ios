import AriaKit
import SwiftUI
import UIKit

/// Over every screen: the "call on another device" banner, the "Moved to"
/// notice, and the "Continue this call here" prompt.
struct CallMoveOverlays: ViewModifier {
    @ObservedObject private var moves = CallMoveModel.shared
    @ObservedObject private var proximity = Proximity.shared
    @ObservedObject private var callManager = CallManager.shared

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                VStack(spacing: Space.xs) {
                    if let notice = moves.notice {
                        Banner(message: .info(notice.message)) { moves.notice = nil }
                            .accessibilityIdentifier("notice.moved")
                            .task(id: notice.id) {
                                UIAccessibility.post(notification: .announcement, argument: notice.message)
                                try? await Task.sleep(for: .seconds(6))
                                if moves.notice?.id == notice.id { moves.notice = nil }
                            }
                    }
                    if let message = moves.errorMessage {
                        Banner(message: .error(message)) { moves.errorMessage = nil }
                    }
                    if let suggested = proximity.suggestion {
                        CallElsewhereBanner(
                            call: suggested,
                            title: String(localized: "Continue this call here"),
                            actionTitle: String(localized: "Continue"),
                            isBusy: moves.isBusy,
                            isMovingHere: moves.isMovingHere(suggested),
                            onAction: { Task { await proximity.acceptSuggestion() } },
                            onDismiss: { proximity.dismissSuggestion() }
                        )
                        .accessibilityIdentifier("banner.handoff")
                    } else if let call = moves.elsewhere {
                        CallElsewhereBanner(
                            call: call,
                            title: CallMoveText.bannerTitle(call),
                            actionTitle: String(localized: "Move here"),
                            isBusy: moves.isBusy,
                            isMovingHere: moves.isMovingHere(call),
                            onAction: { Task { await moves.moveHere(call) } },
                            onDismiss: { moves.dismissBanner() }
                        )
                        .accessibilityIdentifier("banner.callElsewhere")
                    }
                }
                .padding(.horizontal, Space.screenMargin)
                .padding(.top, Space.xs)
            }
            .animation(.smooth, value: moves.elsewhere)
            .animation(.smooth, value: proximity.suggestion)
            // The banner follows the phone's own calls.
            .onChange(of: callManager.registry.count) { _, _ in moves.recompute() }
    }
}

enum CallMoveText {
    /// "Call with Ada on Desk phone".
    static func bannerTitle(_ call: UserCall) -> String {
        String(localized: "Call with \(call.remoteDisplay) on \(call.deviceLabel)")
    }
}

/// "Call with X on <device> · Move here".
struct CallElsewhereBanner: View {
    let call: UserCall
    let title: String
    let actionTitle: String
    let isBusy: Bool
    /// "Move here" is bringing this call here: a spinner and "Moving call
    /// here…" in place of the action, until it is here or has failed.
    var isMovingHere = false
    let onAction: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "phone.arrow.right.fill")
                .foregroundStyle(AriaColor.primary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .ariaFont(.bodySmall)
                    .foregroundStyle(AriaColor.onSurface)
                    .lineLimit(2)
                if isMovingHere {
                    HStack(spacing: Space.xxs) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Moving call here…")
                    }
                    .ariaFont(.label)
                    .foregroundStyle(AriaColor.onSurfaceVariant)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("banner.moving")
                } else {
                    Text("Started \(call.startedAt.formatted(date: .omitted, time: .shortened))")
                        .ariaFont(.label)
                        .foregroundStyle(AriaColor.onSurfaceVariant)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(actionTitle, action: onAction)
                .buttonStyle(.borderedProminent)
                .tint(AriaColor.primary)
                .disabled(isBusy)
                .accessibilityIdentifier("banner.action")
            Button(action: onDismiss) {
                Image(systemName: "xmark")
            }
            .accessibilityLabel(Text("Dismiss"))
        }
        .padding(Space.s)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
        .onChange(of: isMovingHere) { _, moving in
            guard moving else { return }
            AccessibilityNotification.Announcement(String(localized: "Moving call here…")).post()
        }
    }
}

/// The in-call "Move to…" picker: the user's other online devices.
///
/// It opens over the call screen's moving gradient, so it is drawn opaque
/// (the dark app background with a surface card, as every other list is) rather
/// than as the system's translucent partial-height sheet, through which the
/// devices read faintly and Hang-up shows. On an iPhone it is a half-height
/// sheet; at regular width the call screen shows it as a popover from the
/// overflow, clear of the caller and the timer.
struct MoveToView: View {
    @ObservedObject private var moves = CallMoveModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var loaded = false

    /// The popover's size at regular width: room for a few devices.
    static let popoverWidth: CGFloat = 400
    static let popoverHeight: CGFloat = 320
    /// Never shorter than this as a popover: the title and a device, the
    /// rest a scroll away.
    static let minimumPopoverHeight: CGFloat = 150
    /// Never shorter than this as a sheet: a few devices and the title.
    static let minimumSheetHeight: CGFloat = 220

    /// The height available under the call's caller block, when known. The
    /// sheet is that tall, so it starts below the timer whatever the screen
    /// size, text size or rows above.
    var sheetHeight: CGFloat?
    /// The popover's height at regular width: less than `popoverHeight`
    /// where the call screen has less room above the caller.
    var popoverHeight: CGFloat = MoveToView.popoverHeight

    private var detent: PresentationDetent {
        guard let sheetHeight else { return .medium }
        return .height(max(Self.minimumSheetHeight, sheetHeight))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                SectionCard {
                    if moves.devices.isEmpty {
                        Text(loaded ? LocalizedStringKey("No other devices are online.") : LocalizedStringKey("Looking for your devices…"))
                            .ariaFont(.body)
                            .foregroundStyle(AriaColor.onSurfaceVariant)
                            .frame(maxWidth: .infinity, minHeight: ComponentSize.row, alignment: .leading)
                            .accessibilityIdentifier("moveTo.empty")
                    }
                    ForEach(Array(moves.devices.enumerated()), id: \.element.id) { index, device in
                        if index > 0 { Divider() }
                        row(device)
                    }
                }
                if let message = moves.errorMessage {
                    Text(message)
                        .ariaFont(.bodySmall)
                        .foregroundStyle(AriaColor.error)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Space.m)
                        .padding(.top, Space.xs)
                }
            }
            .contentMargins(.horizontal, Space.screenMargin, for: .scrollContent)
            .contentMargins(.vertical, Space.m, for: .scrollContent)
            .background(AriaColor.background)
            .accessibilityIdentifier("moveTo.list")
            .navigationTitle("Move to…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
            }
            .task {
                await moves.loadDevices()
                loaded = true
            }
        }
        .frame(idealWidth: Self.popoverWidth, idealHeight: popoverHeight)
        .presentationDetents([detent])
        .presentationBackground(AriaColor.background)
        // Dark in both appearances, as the call screen and its keypad are,
        // whether it opens as a sheet or as a popover.
        .environment(\.colorScheme, .dark)
    }

    private func row(_ device: UserDevice) -> some View {
        Button {
            Task {
                if await moves.moveOwnCall(to: device) { dismiss() }
            }
        } label: {
            HStack(spacing: Space.s) {
                Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                    .font(.body)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundStyle(AriaColor.primary)
                    .frame(width: ComponentSize.rowIcon)
                    .accessibilityHidden(true)
                Text(device.displayName)
                    .ariaFont(.body)
                    .foregroundStyle(AriaColor.onSurface)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: ComponentSize.row)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(moves.isBusy)
        .accessibilityIdentifier("moveTo.device")
    }
}

/// Settings "Call handoff": the `/me/call-handoff` switches.
struct CallHandoffSection: View {
    @ObservedObject private var proximity = Proximity.shared

    var body: some View {
        SectionCard(title: Text("Call handoff"), footer: footer) {
            ToggleRow(title: "Suggest Nearby Calls", systemImage: "location.viewfinder", isOn: binding(\.suggestNearby))
                .accessibilityIdentifier("settings.handoff.suggest")
            RowDivider()
            ToggleRow(title: "Move Call When I Leave", systemImage: "figure.walk.departure", isOn: binding(\.autoMoveOnLeave))
                .accessibilityIdentifier("settings.handoff.auto")
            RowDivider()
            ToggleRow(title: "Use Bluetooth", systemImage: "dot.radiowaves.left.and.right", isOn: binding(\.ble))
                .accessibilityIdentifier("settings.handoff.ble")
        }
        .disabled(proximity.settings == nil)
        .task { await proximity.becameActive() }
    }

    private var footer: Text? {
        if let message = proximity.errorMessage { return Text(message) }
        if proximity.bluetoothDenied {
            return Text("Bluetooth is turned off for Aria in the iOS Settings app. Turn it on there (Settings > Aria > Bluetooth) so this device can notice your other devices nearby.")
        }
        return Text("Bluetooth lets this device notice your other devices nearby, so a call can continue here. Off unless you turn it on. It only listens and never broadcasts. It works while Aria is open or you are on a call. With the screen locked, iOS decides when Aria gets to check. Your Wi-Fi name is never shared.")
    }

    private func binding(_ key: WritableKeyPath<CallHandoffSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { (proximity.settings ?? .off)[keyPath: key] },
            set: { on in
                proximity.errorMessage = nil
                Task { await proximity.update { $0[keyPath: key] = on } }
            }
        )
    }
}
