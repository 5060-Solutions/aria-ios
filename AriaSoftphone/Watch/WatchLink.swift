import AriaKit
import Foundation
import WatchConnectivity

/// What WatchConnectivity says about the watch right now.
struct WatchSessionState: Equatable {
    var isPaired = false
    var isWatchAppInstalled = false
    var isReachable = false
    var isActivated = false

    /// The watch is a live link away: paired, Aria installed on it, the
    /// session active, and the watch app reachable. Reachability is the
    /// live-link signal; `isPaired` is only the system pairing.
    var isConnected: Bool { isPaired && isWatchAppInstalled && isActivated && isReachable }
}

protocol WatchSessionStateProviding: AnyObject {
    /// Read on the main actor: the controller that provides it lives there.
    @MainActor var sessionState: WatchSessionState { get }
}

/// The phone's connection to the Aria watch app. `WCWatchLink` is the real
/// one; tests use a fake.
///
/// Messages hold the SIP password: never log or print them. Log the kind at
/// most.
protocol WatchLink: WatchSessionStateProviding {
    /// A paired Apple Watch with the Aria watch app installed.
    var hasWatchApp: Bool { get }
    /// userInfo from the watch, on the main actor.
    var onMessage: (([String: Any]) -> Void)? { get set }
    /// The watch was paired, unpaired, or the watch app installed or removed;
    /// on the main actor.
    var onStateChange: (() -> Void)? { get set }
    /// The user switched to another Apple Watch; on the main actor.
    var onWatchChanged: (() -> Void)? { get set }
    func activate()
    /// WCSession.transferUserInfo: queued, delivered when the watch app next runs.
    func transfer(_ message: [String: Any])
    /// WCSession.updateApplicationContext.
    func updateState(_ context: [String: Any]) throws
    /// Cancel every queued pair message that hasn't reached the watch yet: it
    /// holds the SIP password.
    func cancelPendingTransfers()
}

/// `WatchLink` over the default `WCSession`.
final class WCWatchLink: NSObject, WatchLink, WCSessionDelegate {
    var onMessage: (([String: Any]) -> Void)?
    var onStateChange: (() -> Void)?
    var onWatchChanged: (() -> Void)?

    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    var sessionState: WatchSessionState {
        guard let session else { return WatchSessionState() }
        return WatchSessionState(
            isPaired: session.isPaired, isWatchAppInstalled: session.isWatchAppInstalled,
            isReachable: session.isReachable, isActivated: session.activationState == .activated)
    }

    var hasWatchApp: Bool {
        guard let session, session.activationState == .activated else { return false }
        return session.isPaired && session.isWatchAppInstalled
    }

    func activate() {
        guard let session else { return }
        session.delegate = self
        session.activate()
    }

    func transfer(_ message: [String: Any]) {
        session?.transferUserInfo(message)
    }

    func updateState(_ context: [String: Any]) throws {
        guard let session else { return }
        try session.updateApplicationContext(context)
    }

    func cancelPendingTransfers() {
        guard let session else { return }
        for transfer in session.outstandingUserInfoTransfers
        where transfer.userInfo["kind"] as? String == WatchMessageKind.pair.rawValue {
            transfer.cancel()
        }
    }

    // MARK: WCSessionDelegate (called on a background queue)

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        notifyStateChange()
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    /// The user switched to another watch: activate again for the new one.
    func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
        DispatchQueue.main.async { [weak self] in
            self?.onWatchChanged?()
        }
    }

    func sessionWatchStateDidChange(_ session: WCSession) {
        notifyStateChange()
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        notifyStateChange()
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        DispatchQueue.main.async { [weak self] in
            self?.onMessage?(userInfo)
        }
    }

    private func notifyStateChange() {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?()
        }
    }
}
