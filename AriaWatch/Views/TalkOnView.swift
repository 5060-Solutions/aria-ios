import AriaKit
import SwiftUI

/// A Call from the keypad or a recent: the number, and whether it was a
/// long-press (use the last choice) or a tap (show the picker).
struct TalkOnRequest: Identifiable, Hashable {
    let id = UUID()
    let destination: String
    let quick: Bool
}

/// Calling on the watch itself comes in a later update (phase 3).
enum WatchCalling {
    static let reason: TalkOnReason? = .watchCallingLater
}

/// Wraps a screen that has a Call button: emergency numbers go straight to
/// the system dialer; anything else opens "Talk on".
struct TalkOnHost<Content: View>: View {
    let pbx: WatchPBX
    @ViewBuilder let content: (_ onCall: @escaping (String) -> Void,
                               _ onQuickCall: @escaping (String) -> Void) -> Content

    @State private var request: TalkOnRequest?

    var body: some View {
        content({ open($0, quick: false) }, { open($0, quick: true) })
            .navigationDestination(item: $request) { request in
                TalkOnView(request: request, pbx: pbx)
            }
    }

    private func open(_ destination: String, quick: Bool) {
        // The picker is never shown for an emergency number.
        if case .emergency(let dial) = CallRouter.pick(destination, options: []) {
            EmergencyHandoff.open(dial)
            return
        }
        request = TalkOnRequest(destination: destination, quick: quick)
    }
}

/// "Talk on": where to take the call. The devices are asked for each time
/// the screen opens. Once a device is chosen the call runs here too.
struct TalkOnView: View {
    let request: TalkOnRequest
    let pbx: WatchPBX
    var lastChoice: LastChoiceStore = UserDefaultsLastChoiceStore()
    var sessionEnded: @MainActor () -> Void = { WatchState.shared.reload() }

    private enum Screen: Equatable {
        case loading, failed, picker
        case calling(destination: String, device: UserDevice)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var screen: Screen = .loading
    @State private var devices: [UserDevice] = []
    @State private var options: [TalkOnOption] = []
    @State private var note: TalkOnReason?
    /// The choice `note` is about, for "%@ isn't available now".
    @State private var noteTarget: TalkOn?
    /// The long-press route applies to the first load only.
    @State private var routed = false
    /// Made once per call, when a device is chosen, never in `body`.
    @State private var call: RemoteCallModel?

    var body: some View {
        Group {
            if case .calling(let destination, let device) = screen, let call {
                RemoteCallView(model: call, destination: destination, device: device,
                               onChooseAnother: { Task { await load() } },
                               onDone: { dismiss() })
            } else {
                picker
            }
        }
        .navigationTitle("Talk on")
        .task {
            guard !routed else { return }
            await load()
        }
    }

    private var picker: some View {
        List {
            if let note {
                Text(reasonText(note, target: noteTarget))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if screen == .loading {
                ProgressView()
            }
            if screen == .failed {
                Text("Couldn't load your devices.")
                    .font(.footnote)
                Button("Retry") { Task { await load() } }
            }
            ForEach(options, id: \.target) { option in
                Button {
                    choose(option.target)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(name(of: option), systemImage: icon(of: option))
                        if let reason = option.reason {
                            Text(reasonText(reason, target: option.target))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(!option.enabled)
            }
        }
    }

    private func load() async {
        screen = .loading
        note = nil
        noteTarget = nil
        options = TalkOnOptions.build(destination: request.destination, watchReason: WatchCalling.reason, devices: [])
        do {
            devices = try await pbx.devices()
        } catch {
            if case PbxSessionError.notSignedIn = error { sessionEnded() }
            screen = .failed
            return
        }
        options = TalkOnOptions.build(destination: request.destination, watchReason: WatchCalling.reason,
                                      devices: devices)
        if request.quick && !routed {
            routed = true
            let last = lastChoice.last
            apply(CallRouter.quick(request.destination, last: last, options: options, devices: devices), about: last)
        } else {
            routed = true
            apply(CallRouter.pick(request.destination, options: options), about: nil)
        }
    }

    /// A row chosen: remembered for the next long-press, then routed.
    private func choose(_ target: TalkOn) {
        lastChoice.last = target
        apply(CallRouter.chosen(request.destination, choice: target, devices: devices,
                                watchReason: WatchCalling.reason), about: target)
    }

    private func apply(_ route: CallRoute, about target: TalkOn?) {
        switch route {
        case .emergency(let dial):
            EmergencyHandoff.open(dial)
            dismiss()
        case .onDevice(let destination, let device):
            call = RemoteCallModel(pbx: pbx)
            screen = .calling(destination: destination, device: device)
        case .onWatch:
            // Not reachable while the watch row is off.
            note = .watchCallingLater
            noteTarget = .watch
            screen = .picker
        case .choose(let choices, let reason):
            options = choices
            note = reason
            noteTarget = target
            screen = .picker
        }
    }

    private func name(of option: TalkOnOption) -> String {
        switch option.target {
        case .watch: return String(localized: "Apple Watch")
        case .device: return option.label ?? String(localized: "Device")
        }
    }

    private func icon(of option: TalkOnOption) -> String {
        switch option.target {
        case .watch: return "applewatch"
        case .device(let id):
            return devices.first { $0.registrationId == id }?.isPhone == true ? "iphone" : "phone"
        }
    }

    private func reasonText(_ reason: TalkOnReason, target: TalkOn?) -> String {
        switch reason {
        case .watchCallingLater:
            return String(localized: "Coming in a later update")
        case .notANumber:
            return String(localized: "Only phone numbers and extensions")
        case .deviceUnavailable:
            var deviceName = String(localized: "Device")
            if case .device(let id) = target, let device = devices.first(where: { $0.registrationId == id }) {
                deviceName = device.watchName
            }
            return String(localized: "\(deviceName) isn't available now")
        case .noDevices:
            return String(localized: "No other devices are online")
        }
    }
}
