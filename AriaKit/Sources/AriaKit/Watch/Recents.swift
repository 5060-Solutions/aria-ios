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

    public init(id: String, name: String?, number: String, dialable: String?,
                outbound: Bool, missed: Bool, startedAt: Date) {
        self.id = id
        self.name = name
        self.number = number
        self.dialable = dialable
        self.outbound = outbound
        self.missed = missed
        self.startedAt = startedAt
    }
}

public enum Recents {
    /// The PBX's call records as the watch lists them, newest first as given.
    public static func from(_ calls: [PbxApiClient.ServerCall], ownExtension: String) -> [RecentCall] {
        calls.map { call in
            let party = ServerCallParty(call: call, ownExtension: ownExtension)
            let rawUri = party.outbound ? call.toUri : call.fromUri
            return RecentCall(
                id: call.id, name: party.name, number: party.remote,
                dialable: dialable(party.remote, uri: rawUri),
                outbound: party.outbound, missed: party.missed, startedAt: call.startedAt)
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
