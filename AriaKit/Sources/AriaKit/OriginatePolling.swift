import Foundation

/// How a call placed from another device is going, as a UI-free state.
public enum OriginateProgress: Equatable {
    case pending, ringing, connected
    case failed(OriginateError)
}

public enum OriginatePolling {
    /// How often the call is asked about.
    public static let pollInterval: TimeInterval = 2
    /// The PBX settles a call well within this; a longer wait is given up on.
    public static let timeout: TimeInterval = 45
    /// Failed polls in a row (network, server error) before giving up.
    public static let maxPollFailures = 3

    /// Polls until the call settles, the time is up, or the task is canceled (returns nil then).
    /// `onUpdate` sees `.pending`/`.ringing` while in flight; the return value is the final state.
    public static func follow(
        status: () async throws -> PbxApiClient.OriginatedCallStatus,
        sleeper: (TimeInterval) async throws -> Void,
        onUpdate: (OriginateProgress) async -> Void
    ) async -> OriginateProgress? {
        var waited: TimeInterval = 0
        var failures = 0
        while waited <= timeout {
            if Task.isCancelled { return nil }
            do {
                let current = try await status()
                failures = 0
                switch current.status {
                case .pending: await onUpdate(.pending)
                case .ringing: await onUpdate(.ringing)
                case .connected: return .connected
                case .failed: return .failed(.failed(detail: current.detail))
                case .expired: return .failed(.expired)
                }
            } catch {
                if Task.isCancelled { return nil }
                if let final = OriginateError.fromStatusPoll(error) { return .failed(final) }
                failures += 1
                if failures >= maxPollFailures { return .failed(.lostContact) }
            }
            do { try await sleeper(pollInterval) } catch { return nil }
            waited += pollInterval
        }
        return .failed(.timedOut)
    }
}
