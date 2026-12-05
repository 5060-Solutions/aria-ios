import AriaKit
import Foundation

// "Call from another device": ask the PBX to ring one of the user's other
// devices and have it dial a number (`POST /me/calls`). The other end of it,
// the push that rings this phone, is in `OriginateCall.swift`.
//
// How the PBX does it for an Aria app: it INVITEs the app's registration with
// inactive media and a marker (`X-Aria-Originate`), the app answers inactive,
// the PBX sends an in-dialog REFER and a BYE, and the app then places an
// ordinary outgoing call to the number itself.

enum OriginateLabel {}

// `PbxApiClient.OriginatedCallStatus`, `placeCall`, `originatedCallStatus` and
// `OriginateError` are in AriaKit; the words the user sees are here.

// MARK: - Errors

extension OriginateError {
    /// What the user is told, in their words.
    var message: String {
        switch self {
        case .emergency, .api(statusCode: 422):
            return String(localized: "Calling rules do not allow this call from another device. Dial emergency numbers on this phone itself.")
        case .notSignedIn:
            return String(localized: "Sign in to place a call from another device.")
        case .api(statusCode: 400):
            return String(localized: "That number is not valid.")
        case .api(statusCode: 403):
            return String(localized: "Your account has no extension that can place calls.")
        case .api(statusCode: 404):
            return String(localized: "That device is no longer on your account.")
        case .api(statusCode: 409):
            return String(localized: "That device is offline or cannot place calls right now.")
        case .api(statusCode: 429):
            return String(localized: "Too many calls from other devices. Try again in a minute.")
        case .failed(let detail):
            if let reason = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty { return reason }
            return String(localized: "The call could not be placed.")
        case .expired:
            return String(localized: "The device did not answer in time.")
        case .timedOut:
            return String(localized: "The call could not be placed in time.")
        case .unknownStatus:
            return String(localized: "The PBX gave an answer this app does not understand.")
        case .statusRejected(statusCode: 401):
            return String(localized: "Your session has ended. Sign in again to place calls from another device.")
        case .statusRejected:
            return String(localized: "The PBX can no longer tell how this call is going.")
        case .lostContact:
            return String(localized: "Lost contact with the PBX while placing the call.")
        case .api, .other:
            return String(localized: "The call could not be placed.")
        }
    }
}

// MARK: - Backend

protocol OriginateBackend {
    func devices() async throws -> [UserDevice]
    /// POST /me/calls → the call id.
    func placeCall(destination: String, deviceId: String) async throws -> String
    func status(callId: String) async throws -> PbxApiClient.OriginatedCallStatus
}

enum OriginateBackends {
    /// Fixtures in fixture mode, else the PBX.
    static var current: OriginateBackend {
        #if DEBUG
        if FixtureMode.isActive { return FixtureOriginateBackend() }
        #endif
        return LiveOriginateBackend()
    }
}

struct LiveOriginateBackend: OriginateBackend {
    private func withClient<T>(_ operation: @escaping (PbxApiClient, String) async throws -> T) async throws -> T {
        let apiUrl = AccountSettings.load().apiUrl
        guard !apiUrl.isEmpty else { throw PbxSessionError.notSignedIn }
        let client = PbxApiClient(baseUrl: apiUrl)
        return try await PbxSession.shared.authorized { try await operation(client, $0) }
    }

    func devices() async throws -> [UserDevice] {
        try await withClient { try await $0.userDevices(jwt: $1) }
    }

    func placeCall(destination: String, deviceId: String) async throws -> String {
        try await withClient { try await $0.placeCall(jwt: $1, destination: destination, deviceId: deviceId) }
    }

    func status(callId: String) async throws -> PbxApiClient.OriginatedCallStatus {
        let tenantId = UserDefaults.standard.string(forKey: AccountSettings.Key.tenantId) ?? ""
        return try await withClient {
            try await $0.originatedCallStatus(jwt: $1, tenantId: tenantId, callId: callId)
        }
    }
}

// MARK: - Model

/// The user's devices that can place a call, and one such call in progress.
@MainActor
final class OriginateModel: ObservableObject {
    static let shared = OriginateModel(backend: OriginateBackends.current)
    /// How often the call is asked about.
    static let pollInterval: TimeInterval = 2
    /// The PBX settles a call well within this; a longer wait is given up on.
    static let timeout: TimeInterval = 45
    /// Failed polls in a row (network, server error) before giving up.
    static let maxPollFailures = 3

    enum Progress: Equatable {
        case idle
        /// The PBX has the request; it has not reached the device.
        case contacting(device: String)
        /// The device is ringing: answering it places the call.
        case ringing(device: String)
        case connected(device: String)
        case failed(OriginateError)

        var isInFlight: Bool {
            switch self {
            case .contacting, .ringing: return true
            case .idle, .connected, .failed: return false
            }
        }

        /// What to show, nil when idle.
        var message: String? {
            switch self {
            case .idle: return nil
            case .contacting(let device): return String(localized: "Contacting \(device)…")
            case .ringing(let device): return String(localized: "Answer the call on \(device) to place it.")
            case .connected(let device): return String(localized: "Calling from \(device)")
            case .failed(let error): return error.message
            }
        }
    }

    /// Devices offered as "Call from <device>": the PBX says they can place
    /// calls, and they are not this phone.
    @Published private(set) var devices: [UserDevice] = []
    @Published private(set) var progress: Progress = .idle
    /// Whether the device the call was asked of is a phone running Aria.
    private var targetIsPhone = false

    /// What to tell the person, nil when idle. While a phone has not yet
    /// answered, it says what to do there.
    var message: String? {
        switch progress {
        case .contacting where targetIsPhone, .ringing where targetIsPhone: return OriginateLabel.answerOnPhone
        default: return progress.message
        }
    }

    var isBusy: Bool { progress.isInFlight }

    private let backend: OriginateBackend
    private let ownRegistrationId: () async -> String?
    private let sleeper: (TimeInterval) async throws -> Void
    private var pollTask: Task<Void, Never>?

    init(
        backend: OriginateBackend,
        ownRegistrationId: @escaping () async -> String? = { await CallMoveModel.shared.ownRegistration() },
        sleeper: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.backend = backend
        self.ownRegistrationId = ownRegistrationId
        self.sleeper = sleeper
    }

    /// Devices to offer: `can_place_calls`, online, and not this phone. This
    /// phone is found by its registration id (the one the PBX has for this
    /// app's device id, see `CallMoveModel.ownRegistration`). When that is
    /// unknown nothing is offered, so the phone is never offered to itself.
    nonisolated static func offered(_ devices: [UserDevice], ownRegistrationId: String?) -> [UserDevice] {
        guard let ownRegistrationId else { return [] }
        return devices.filter { $0.canPlaceCalls && $0.online && $0.registrationId != ownRegistrationId }
    }

    /// Bumped by `reset()`: a load that began before it must not land after.
    private var generation = 0
    private var loaded = false

    /// Once per session and account: the dialer calls this on every
    /// appearance, only the first does any work.
    func loadDevicesIfNeeded() async {
        guard !loaded else { return }
        await loadDevices()
    }

    /// Always asks (foreground, refresh). A failure clears the list.
    func loadDevices() async {
        let started = generation
        let list: [UserDevice]
        do {
            let all = try await backend.devices()
            list = Self.offered(all, ownRegistrationId: await ownRegistrationId())
        } catch {
            guard started == generation else { return }
            devices = []
            loaded = false
            return
        }
        guard started == generation else { return }
        devices = list
        loaded = true
    }

    /// The "Call from another device" menu: a device can place the call and
    /// the number is not an emergency number.
    func offersMenu(for number: String) -> Bool {
        let trimmed = number.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !devices.isEmpty && !EmergencyDialer.isEmergency(trimmed)
    }

    func dismiss() {
        guard !progress.isInFlight else { return }
        progress = .idle
    }

    func reset() {
        pollTask?.cancel()
        pollTask = nil
        devices = []
        loaded = false
        generation += 1
        progress = .idle
    }

    /// Ask the PBX to ring `device` and dial `destination` from it.
    /// Returns once the request is accepted; `progress` follows the call.
    func call(_ destination: String, from device: UserDevice) async {
        guard !isBusy else { return }
        let number = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !number.isEmpty else { return }
        // Emergency numbers are for the phone itself: never sent to the PBX.
        guard !EmergencyDialer.isEmergency(number) else {
            progress = .failed(.emergency)
            return
        }
        let name = device.displayName
        targetIsPhone = device.isPhone
        progress = .contacting(device: name)
        do {
            let callId = try await backend.placeCall(destination: number, deviceId: device.registrationId)
            pollTask?.cancel()
            pollTask = Task { [weak self] in await self?.follow(callId: callId, device: name) }
        } catch {
            progress = .failed(OriginateError.from(error))
        }
    }

    /// Poll the call until the PBX settles it or the time is up.
    func follow(callId: String, device: String) async {
        var waited: TimeInterval = 0
        var failures = 0
        while waited <= Self.timeout {
            if Task.isCancelled { return }
            do {
                let status = try await backend.status(callId: callId)
                failures = 0
                switch status.status {
                case .pending: progress = .contacting(device: device)
                case .ringing: progress = .ringing(device: device)
                case .connected:
                    progress = .connected(device: device)
                    return
                case .failed:
                    progress = .failed(.failed(detail: status.detail))
                    return
                case .expired:
                    progress = .failed(.expired)
                    return
                }
            } catch {
                if Task.isCancelled { return }
                if let final = OriginateError.fromStatusPoll(error) {
                    progress = .failed(final)
                    return
                }
                failures += 1
                if failures >= Self.maxPollFailures {
                    progress = .failed(.lostContact)
                    return
                }
            }
            do { try await sleeper(Self.pollInterval) } catch { return }
            waited += Self.pollInterval
        }
        progress = .failed(.timedOut)
    }

    /// Wait for the poll to finish (tests).
    func waitForFollow() async { await pollTask?.value }
}
