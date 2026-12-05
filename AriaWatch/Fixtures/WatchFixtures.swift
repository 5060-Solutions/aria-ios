#if DEBUG
import AriaKit
import Foundation

/// Canned data for screenshots: launch with `-WatchFixtures`.
enum WatchFixtures {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-WatchFixtures") }

    static let pbx = FixtureWatchPBX()
}

final class FixtureWatchPBX: WatchPBX {
    func signOut() async {}

    func recentCalls(limit: Int) async throws -> [PbxApiClient.ServerCall] {
        let now = Date()
        func call(_ id: String, _ direction: String, _ number: String, _ name: String?,
                  _ disposition: String, minutesAgo: Double) -> PbxApiClient.ServerCall {
            let inbound = direction == "inbound"
            return PbxApiClient.ServerCall(
                id: id, direction: direction,
                fromUri: inbound ? "sip:\(number)@pbx" : "sip:101@pbx",
                toUri: inbound ? "sip:101@pbx" : "sip:\(number)@pbx",
                fromNumber: inbound ? number : nil, fromName: inbound ? name : nil,
                toNumber: inbound ? nil : number, toName: inbound ? nil : name,
                disposition: disposition, startedAt: now.addingTimeInterval(-minutesAgo * 60),
                answeredAt: nil, endedAt: nil, durationSecs: 30)
        }
        return [
            call("1", "inbound", "+13035550100", "Ann Lee", "no_answer", minutesAgo: 12),
            call("2", "outbound", "102", "Sam Ortiz", "answered", minutesAgo: 95),
            call("3", "inbound", "+13035550177", nil, "answered", minutesAgo: 300),
        ]
    }
}
#endif
