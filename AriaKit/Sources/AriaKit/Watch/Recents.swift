import Foundation

public struct RecentCall: Identifiable, Equatable {
    public let id: String
    public let name: String?
    public let number: String
    /// What to dial back: digits with optional +, an extension, or a SIP user
    /// part; nil for anonymous.
    public let dialable: String?
    public let outbound: Bool
    public let missed: Bool
    public let startedAt: Date
    /// What the phone's own History says about this call, when it says more
    /// than the PBX's record; nil to go by the record.
    public let outcome: RecentOutcome?

    public init(id: String, name: String?, number: String, dialable: String?,
                outbound: Bool, missed: Bool, startedAt: Date, outcome: RecentOutcome? = nil) {
        self.id = id
        self.name = name
        self.number = number
        self.dialable = dialable
        self.outbound = outbound
        self.missed = missed
        self.startedAt = startedAt
        self.outcome = outcome
    }
}

/// How the phone's History labels a call that rang it, where the PBX's
/// record says no more than "missed".
public enum RecentOutcome: String, Codable, Equatable, Sendable {
    /// Picked up on another of the user's devices.
    case answeredElsewhere = "answered_elsewhere"
    /// Turned away as busy while the user was on another call.
    case missedOnAnotherCall = "missed_on_another_call"
    /// Declined by the user.
    case declined

    /// Whether the call counts as missed, as History shows it.
    public var missed: Bool { self == .missedOnAnotherCall }
}

/// The phone's outcomes for the PBX's call records, keyed by record id
/// (`/cdrs` `id`). The phone files the PBX's records into its History and
/// knows which of its own calls each one is; it sends the outcomes of those
/// matches, so the watch never has to guess which call is which. Holds record
/// ids and outcomes only: no numbers or names.
///
/// Sent with `transferUserInfo` as `["kind": "recent-outcomes", "body": <JSON>]`;
/// the newest one replaces the last.
public struct WatchRecentOutcomes: Equatable, Sendable {
    public let tenantDomain: String
    public let extensionNumber: String
    public let outcomes: [String: RecentOutcome]

    public init(tenantDomain: String, extensionNumber: String, outcomes: [String: RecentOutcome]) {
        self.tenantDomain = tenantDomain
        self.extensionNumber = extensionNumber
        self.outcomes = outcomes
    }

    /// The wire form: outcome names as strings, so one this watch does not
    /// know drops that call alone instead of the whole message.
    private struct Body: Codable {
        let tenantDomain: String
        let extensionNumber: String
        let outcomes: [String: String]
    }

    private var body: Body {
        Body(tenantDomain: tenantDomain, extensionNumber: extensionNumber,
             outcomes: outcomes.mapValues(\.rawValue))
    }

    private init(_ body: Body) {
        self.init(tenantDomain: body.tenantDomain, extensionNumber: body.extensionNumber,
                  outcomes: body.outcomes.compactMapValues(RecentOutcome.init(rawValue:)))
    }

    public func message() throws -> [String: Any] {
        try encodeMessage(.recentOutcomes, body)
    }

    public static func from(message: [String: Any]) -> WatchRecentOutcomes? {
        decodeMessage(.recentOutcomes, message, as: Body.self).map(WatchRecentOutcomes.init)
    }

    /// For keeping on the watch.
    public func encoded() -> Data? {
        try? makeEncoder().encode(body)
    }

    public static func decode(_ data: Data?) -> WatchRecentOutcomes? {
        guard let data, let body = try? makeDecoder().decode(Body.self, from: data) else { return nil }
        return WatchRecentOutcomes(body)
    }

    /// The outcomes when they belong to this account, none otherwise.
    public func outcomes(tenantDomain: String, extensionNumber: String) -> [String: RecentOutcome] {
        guard self.tenantDomain.lowercased() == tenantDomain.lowercased(),
              self.extensionNumber == extensionNumber else { return [:] }
        return outcomes
    }
}

public enum Recents {
    /// The PBX's call records as the watch lists them, newest first as given.
    /// `outcomes` (record id to the phone's outcome, `WatchRecentOutcomes`)
    /// relabels the records the phone matched to its own calls; a record
    /// without one keeps its own label.
    public static func from(_ calls: [PbxApiClient.ServerCall], ownExtension: String,
                            outcomes: [String: RecentOutcome] = [:]) -> [RecentCall] {
        calls.map { call in
            let party = ServerCallParty(call: call, ownExtension: ownExtension)
            let rawUri = party.outbound ? call.toUri : call.fromUri
            // Every outcome is about a call that rang the phone: an outgoing
            // record is another call, whatever the id says.
            let outcome = party.outbound ? nil : outcomes[call.id]
            return RecentCall(
                id: call.id, name: party.name, number: party.isWithheld ? "" : party.remote,
                dialable: party.isWithheld ? nil : dialable(party.remote, uri: rawUri),
                outbound: party.outbound, missed: outcome?.missed ?? party.missed, startedAt: call.startedAt,
                outcome: outcome)
        }
    }

    /// Missed calls newer than `since` (all of them when nil).
    public static func missed(in recents: [RecentCall], since: Date?) -> Int {
        recents.filter { call in call.missed && (since.map { $0 < call.startedAt } ?? true) }.count
    }

    private static func dialable(_ remote: String, uri: String) -> String? {
        let user = ServerCallParty.userPart(remote)
        if user.isEmpty || user.lowercased() == "anonymous" { return nil }
        if uri.lowercased().contains("@anonymous.invalid") { return nil }
        return user
    }
}
