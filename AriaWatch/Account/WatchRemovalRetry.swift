import AriaKit
import Foundation

/// Tries the removals the watch left pending (a device registered after an
/// unpair that the PBX could not remove). Runs when the app next becomes
/// active, and only for the account the watch holds: any other entry is
/// dropped, because the iPhone is the one that retries for an account that
/// was wiped.
struct WatchRemovalRetry {
    let store: WatchAccountStore
    /// Removes a device through the watch's session. Throws
    /// `PbxSessionError.notSignedIn` when the session is gone.
    let unregister: (_ deviceId: String, _ apiUrl: String) async throws -> UnregisterOutcome

    func run() async {
        for entry in store.pendingRemovals.entries {
            guard !store.needsPairing, store.account?.identity == entry.account else {
                store.pendingRemovals.remove(deviceId: entry.deviceId)
                continue
            }
            do {
                switch try await unregister(entry.deviceId, entry.account.apiUrl) {
                case .removed, .rejected: store.pendingRemovals.remove(deviceId: entry.deviceId)
                case .retry: break
                }
            } catch PbxSessionError.notSignedIn {
                store.pendingRemovals.remove(deviceId: entry.deviceId)
            } catch {
                // Kept: the next activation tries again.
            }
        }
    }
}
