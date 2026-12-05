import Foundation

/// What the watch's forwarding screen decides before it asks the PBX.
public enum ForwardingRules {
    /// The iPhone's forwarding screen default.
    public static let defaultRingTimeoutSecs = 20
    /// The iPhone's clamp.
    public static let ringTimeoutRange = 5...300
    /// The order the screen lists the three kinds.
    public static let order: [PbxApiClient.ForwardType] = [.unconditional, .busy, .noAnswer]

    /// Turning a forward on needs a destination when there is none yet.
    public static func needsDestination(existing: PbxApiClient.CallForward?, enabling: Bool) -> Bool {
        guard enabling else { return false }
        guard let existing else { return true }
        return existing.destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public enum DestinationProblem: Equatable { case empty, emergency }

    /// Why `destination` cannot be sent, or nil. The PBX refuses emergency
    /// numbers too; the watch never sends one.
    public static func destinationProblem(_ destination: String) -> DestinationProblem? {
        if destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .empty }
        if EmergencyNumbers.isEmergency(destination) { return .emergency }
        return nil
    }

    /// Recent numbers to offer as a destination: dialable, not emergency,
    /// each once, in the order given.
    public static func suggestions(from recents: [RecentCall]) -> [String] {
        var seen = Set<String>()
        return recents.compactMap(\.dialable).filter { number in
            destinationProblem(number) == nil && seen.insert(number).inserted
        }
    }
}
