import AriaKit
import Foundation

extension WatchRecentOutcomes {
    /// How many of History's newest calls are looked at: the watch lists the
    /// PBX's 50 newest records.
    static let recordLimit = 200

    /// History's outcomes for the PBX records it matched to calls on this
    /// phone (`CallRecord.serverId`, set by `CallHistoryStore.merge`). A call
    /// not matched yet is left out: the watch keeps the record's own label
    /// rather than guess which record it is.
    init(records: [CallRecord], tenantDomain: String, extensionNumber: String) {
        var outcomes: [String: RecentOutcome] = [:]
        for record in records.lazy.filter({ $0.lineID == nil }).prefix(Self.recordLimit) {
            guard let serverId = record.serverId, let outcome = record.watchOutcome else { continue }
            outcomes[serverId] = outcome
        }
        self.init(tenantDomain: tenantDomain, extensionNumber: extensionNumber, outcomes: outcomes)
    }
}

extension CallRecord {
    /// History's outcome where the PBX's record of the call would only say
    /// "missed"; nil when the record's own label already matches History.
    var watchOutcome: RecentOutcome? {
        guard direction == .inbound else { return nil }
        if isMissedOnAnotherCall { return .missedOnAnotherCall }
        switch outcome {
        case .answeredElsewhere: return .answeredElsewhere
        case .rejected: return .declined
        default: return nil
        }
    }
}
