import AriaKit
import Foundation
import Observation

extension UserDevice {
    /// The device's name as the watch shows it: its label, its user agent, or
    /// "Device". The same rules as the iPhone app's `displayName`.
    var watchName: String {
        if let label, !label.isEmpty { return label }
        if let userAgent, !userAgent.isEmpty { return userAgent }
        return String(localized: "Device")
    }
}

extension OriginateError {
    /// What the watch tells the person; the iPhone app's wording, except the
    /// emergency refusal, which points at the watch's own phone app.
    var watchMessage: String {
        switch self {
        case .emergency, .api(statusCode: 422):
            return String(localized: "Calling rules do not allow this call from another device. Emergency numbers open the phone app on your watch.")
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

/// One call placed on another of the person's devices (`POST /me/calls`),
/// followed until the PBX settles it. The status is polled only while the
/// call is in progress and its screen is up.
@MainActor @Observable
final class RemoteCallModel {
    enum Phase: Equatable {
        case idle
        /// The PBX has the request; it has not reached the device.
        case contacting(String)
        /// The device is ringing (a phone) or dialing (a desk phone).
        case ringing(String)
        case connected(String)
        case failed(OriginateError)
    }

    private(set) var phase: Phase = .idle

    private let pbx: WatchPBX
    private let sleeper: (TimeInterval) async throws -> Void
    private let sessionEnded: @MainActor () -> Void
    private var task: Task<Void, Never>?

    /// - sessionEnded: called when the PBX refused the watch's sign-in, so the
    ///   root view can switch to "Set up again".
    init(pbx: WatchPBX,
         sleeper: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         sessionEnded: @escaping @MainActor () -> Void = { WatchState.shared.reload() }) {
        self.pbx = pbx
        self.sleeper = sleeper
        self.sessionEnded = sessionEnded
    }

    private var inFlight: Bool {
        switch phase {
        case .contacting, .ringing: return true
        case .idle, .connected, .failed: return false
        }
    }

    /// Ask the PBX to ring `device` and have it dial `destination`, then follow
    /// the call. Returns when it settles or is canceled (by `cancel()` or by
    /// the caller's task, e.g. the screen going away).
    func start(destination: String, device: UserDevice) async {
        guard !inFlight else { return }
        // Checked again here: an emergency number never reaches the PBX.
        if EmergencyNumbers.isEmergency(destination) {
            phase = .failed(.emergency)
            return
        }
        guard let number = RemoteDestination.normalize(destination) else {
            phase = .failed(.api(statusCode: 400))
            return
        }
        let name = device.watchName
        phase = .contacting(name)
        let work = Task { [weak self] () -> Void in
            await self?.run(number: number, deviceId: device.registrationId, name: name)
        }
        task = work
        await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    /// Stop following the call. The PBX call itself goes on.
    func cancel() {
        task?.cancel()
        task = nil
        if inFlight { phase = .idle }
    }

    private func run(number: String, deviceId: String, name: String) async {
        let callId: String
        do {
            callId = try await pbx.placeCall(destination: number, deviceId: deviceId)
        } catch {
            guard !Task.isCancelled else { return }
            fail(OriginateError.from(error))
            return
        }
        let final = await OriginatePolling.follow(
            status: { [pbx] in try await pbx.callStatus(callId: callId) },
            sleeper: sleeper,
            onUpdate: { [weak self] update in
                guard let self, !Task.isCancelled else { return }
                self.phase = update == .ringing ? .ringing(name) : .contacting(name)
            })
        guard let final, !Task.isCancelled else { return }
        switch final {
        case .connected: phase = .connected(name)
        case .failed(let error): fail(error)
        case .pending: phase = .contacting(name)
        case .ringing: phase = .ringing(name)
        }
    }

    private func fail(_ error: OriginateError) {
        phase = .failed(error)
        if error == .notSignedIn || error == .statusRejected(statusCode: 401) { sessionEnded() }
    }
}
