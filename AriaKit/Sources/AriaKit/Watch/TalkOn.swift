import Foundation

/// Where the person talks: on the watch itself, or on one of their devices
/// that the PBX rings and has dial the number (`POST /me/calls`).
public enum TalkOn: Hashable {
    case watch
    case device(registrationId: String)
}

/// Why a choice is not offered, or why the picker opened instead of calling.
public enum TalkOnReason: Equatable {
    /// Calling on the watch itself comes in a later update.
    case watchCallingLater
    /// Devices dial only phone numbers and extensions.
    case notANumber
    /// The remembered or chosen device is not online or cannot place calls.
    case deviceUnavailable
    /// No device can place the call.
    case noDevices
}

/// One row of the "Talk on" picker.
public struct TalkOnOption: Equatable {
    public let target: TalkOn
    /// The device's own label or user agent; nil for the watch, and for a
    /// device with neither (the app shows its own word for those).
    public let label: String?
    public let enabled: Bool
    public let reason: TalkOnReason?

    public init(target: TalkOn, label: String?, enabled: Bool, reason: TalkOnReason?) {
        self.target = target
        self.label = label
        self.enabled = enabled
        self.reason = reason
    }
}

public enum TalkOnOptions {
    /// Devices that can be asked to place a call: online and `can_place_calls`.
    public static func callable(_ devices: [UserDevice]) -> [UserDevice] {
        devices.filter { $0.online && $0.canPlaceCalls }
    }

    /// Watch first (disabled with `watchReason` when non-nil), then each online
    /// device with canPlaceCalls, in the PBX's order. Devices are disabled with
    /// `.notANumber` when `destination` is not a phone number or extension.
    /// A registration the PBX lists twice is offered once (its first row), so
    /// each option's target is unique.
    public static func build(destination: String, watchReason: TalkOnReason?, devices: [UserDevice]) -> [TalkOnOption] {
        let dialable = RemoteDestination.normalize(destination) != nil
        let watch = TalkOnOption(target: .watch, label: nil, enabled: watchReason == nil, reason: watchReason)
        var seen = Set<String>()
        let unique = callable(devices).filter { seen.insert($0.registrationId).inserted }
        return [watch] + unique.map { device in
            TalkOnOption(target: .device(registrationId: device.registrationId),
                         label: [device.label, device.userAgent].compactMap { $0 }.first { !$0.isEmpty },
                         enabled: dialable, reason: dialable ? nil : .notANumber)
        }
    }
}

/// What to do with a Call.
public enum CallRoute: Equatable {
    case onWatch(String)
    /// `destination` is already normalized for the PBX.
    case onDevice(destination: String, device: UserDevice)
    /// Hand the number to the system dialer; never to the PBX.
    case emergency(String)
    /// Show the picker, with `note` on top when set.
    case choose([TalkOnOption], note: TalkOnReason?)
}

/// Every function checks for an emergency number before anything else.
public enum CallRouter {
    /// A tap on Call: the picker (or the system dialer for an emergency number).
    public static func pick(_ destination: String, options: [TalkOnOption]) -> CallRoute {
        if EmergencyNumbers.isEmergency(destination) { return .emergency(destination) }
        return .choose(options, note: pickerNote(options))
    }

    /// A long-press on Call: the remembered choice when it can take the call,
    /// else the picker with the reason it opened.
    public static func quick(_ destination: String, last: TalkOn?, options: [TalkOnOption],
                             devices: [UserDevice]) -> CallRoute {
        if EmergencyNumbers.isEmergency(destination) { return .emergency(destination) }
        switch last {
        case nil:
            return .choose(options, note: pickerNote(options))
        case .watch:
            guard let watch = options.first(where: { $0.target == .watch }), watch.enabled else {
                let reason = options.first { $0.target == .watch }?.reason
                return .choose(options, note: reason ?? pickerNote(options))
            }
            return .onWatch(destination)
        case .device(let registrationId):
            if !options.contains(where: isDevice) { return .choose(options, note: .noDevices) }
            guard let option = options.first(where: { $0.target == .device(registrationId: registrationId) }),
                  let device = callable(registrationId, in: devices) else {
                return .choose(options, note: .deviceUnavailable)
            }
            guard option.enabled, let number = RemoteDestination.normalize(destination) else {
                return .choose(options, note: option.reason ?? .notANumber)
            }
            return .onDevice(destination: number, device: device)
        }
    }

    /// A row chosen in the picker. `watchReason` is why the watch cannot take
    /// calls yet (nil once it can).
    public static func chosen(_ destination: String, choice: TalkOn, devices: [UserDevice],
                              watchReason: TalkOnReason? = nil) -> CallRoute {
        if EmergencyNumbers.isEmergency(destination) { return .emergency(destination) }
        let options = TalkOnOptions.build(destination: destination, watchReason: watchReason, devices: devices)
        switch choice {
        case .watch:
            if let watchReason { return .choose(options, note: watchReason) }
            return .onWatch(destination)
        case .device(let registrationId):
            guard let device = callable(registrationId, in: devices) else {
                return .choose(options, note: .deviceUnavailable)
            }
            guard let number = RemoteDestination.normalize(destination) else {
                return .choose(options, note: .notANumber)
            }
            return .onDevice(destination: number, device: device)
        }
    }

    /// No device rows: `.noDevices`; device rows but none enabled because of
    /// the number: `.notANumber`; otherwise nothing to say.
    private static func pickerNote(_ options: [TalkOnOption]) -> TalkOnReason? {
        let deviceOptions = options.filter(isDevice)
        if deviceOptions.isEmpty { return .noDevices }
        if !deviceOptions.contains(where: \.enabled), deviceOptions.contains(where: { $0.reason == .notANumber }) {
            return .notANumber
        }
        return nil
    }

    private static func isDevice(_ option: TalkOnOption) -> Bool {
        if case .device = option.target { return true }
        return false
    }

    private static func callable(_ registrationId: String, in devices: [UserDevice]) -> UserDevice? {
        TalkOnOptions.callable(devices).first { $0.registrationId == registrationId }
    }
}
