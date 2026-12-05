import AriaKit
import Foundation
@testable import AriaWatch

/// A `WatchPBX` answering from canned values. Later tasks add their calls.
final class FakeWatchPBX: WatchPBX {
    var recents: Result<[PbxApiClient.ServerCall], Error> = .success([])
    private(set) var recentLimits: [Int] = []
    private(set) var signOuts = 0

    func signOut() async { signOuts += 1 }

    func recentCalls(limit: Int) async throws -> [PbxApiClient.ServerCall] {
        recentLimits.append(limit)
        return try recents.get()
    }
}
