import AriaKit
import Foundation
import Observation

/// Do Not Disturb and the three call forwards: loaded when the screen shows,
/// every change asked of the PBX before it shows.
@MainActor @Observable
final class ForwardingModel {
    /// nil until loaded.
    private(set) var dnd: Bool?
    private(set) var forwards: [PbxApiClient.CallForward] = []
    private(set) var busy = false
    private(set) var error: String?

    private let pbx: WatchPBX
    private let sessionEnded: @MainActor () -> Void

    /// - sessionEnded: called when the PBX refused the watch's sign-in, so the
    ///   root view can switch to "Set up again".
    init(pbx: WatchPBX, sessionEnded: @escaping @MainActor () -> Void = { WatchState.shared.reload() }) {
        self.pbx = pbx
        self.sessionEnded = sessionEnded
    }

    func forward(_ type: PbxApiClient.ForwardType) -> PbxApiClient.CallForward? {
        forwards.first { $0.forwardType == type }
    }

    func refresh() async {
        // Both load before either shows: a forwards failure after DND loads
        // keeps `dnd` nil, so the switches stay locked over an empty list.
        do {
            let loadedDnd = try await pbx.features().doNotDisturb
            let loadedForwards = try await pbx.forwards()
            dnd = loadedDnd
            forwards = loadedForwards
            error = nil
        } catch {
            fail(error, String(localized: "Couldn't load. Tap to try again."))
        }
    }

    /// Shown at once, undone if the PBX refuses.
    func setDnd(_ on: Bool) async {
        let before = dnd
        dnd = on
        error = nil
        busy = true
        defer { busy = false }
        do {
            try await pbx.setDoNotDisturb(on)
        } catch {
            dnd = before
            fail(error, String(localized: "Couldn't save the change."))
        }
    }

    /// Switch a forward on or off. False: it has no destination yet, so the
    /// caller asks for one and then calls `setDestination(_:_:enabling:)`.
    func setEnabled(_ type: PbxApiClient.ForwardType, _ enabled: Bool) async -> Bool {
        let existing = forward(type)
        if ForwardingRules.needsDestination(existing: existing, enabling: enabled) { return false }
        guard let existing else { return true }
        // A forward set elsewhere to an emergency number is never switched on
        // from the watch; switching it off is fine.
        if enabled, ForwardingRules.destinationProblem(existing.destination) == .emergency {
            error = Self.emergencyMessage
            return true
        }
        await save(type, destination: existing.destination, ringTimeoutSecs: existing.ringTimeoutSecs, enabled: enabled)
        return true
    }

    /// Set where a forward goes. A new forward is created on, with the
    /// default ring time; an existing one keeps its ring time and, unless
    /// `enabling`, its switch.
    func setDestination(_ type: PbxApiClient.ForwardType, _ destination: String, enabling: Bool = false) async {
        switch ForwardingRules.destinationProblem(destination) {
        case .empty:
            error = String(localized: "Enter a number")
            return
        case .emergency:
            error = Self.emergencyMessage
            return
        case nil:
            break
        }
        let number = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = forward(type)
        await save(type, destination: number,
                   ringTimeoutSecs: existing?.ringTimeoutSecs ?? ForwardingRules.defaultRingTimeoutSecs,
                   enabled: enabling || (existing?.enabled ?? true))
    }

    private static var emergencyMessage: String {
        String(localized: "Calls can't be forwarded to emergency numbers.")
    }

    private func save(_ type: PbxApiClient.ForwardType, destination: String, ringTimeoutSecs: Int,
                      enabled: Bool) async {
        error = nil
        busy = true
        defer { busy = false }
        do {
            let saved: PbxApiClient.CallForward
            if let existing = forward(type) {
                saved = try await pbx.updateForward(id: existing.id, destination: destination,
                                                    ringTimeoutSecs: ringTimeoutSecs, enabled: enabled)
            } else {
                saved = try await pbx.createForward(type: type, destination: destination,
                                                    ringTimeoutSecs: ringTimeoutSecs, enabled: enabled)
            }
            if let index = forwards.firstIndex(where: { $0.id == saved.id }) {
                forwards[index] = saved
            } else {
                forwards.append(saved)
            }
        } catch {
            fail(error, String(localized: "Couldn't save the change."))
        }
    }

    /// The PBX's own words for a refusal (it says why a number cannot be a
    /// destination); a plain message for anything else.
    private func fail(_ cause: Error, _ message: String) {
        if case PbxSessionError.notSignedIn = cause { sessionEnded() }
        if case PbxApiClient.ApiError.httpError(let code, let text) = cause,
           (400..<500).contains(code), ![401, 403].contains(code), !text.isEmpty {
            error = text
        } else {
            error = message
        }
    }
}
