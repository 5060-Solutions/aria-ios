import AriaKit
import Foundation
import WatchConnectivity

/// The watch's connection to the Aria iPhone app.
///
/// Messages hold the SIP password: never log or print them.
final class PhoneLink: NSObject, WCSessionDelegate {
    static let shared = PhoneLink()

    /// Pair messages and pairing states are applied one at a time, in
    /// arrival order.
    @MainActor private var pairing: Task<Void, Never>?
    @MainActor private var setupAsk = WatchSetupAsk()

    @MainActor private lazy var handler = WatchPairingHandler(
        store: WatchServices.store,
        signIn: { await WatchSignIn(store: WatchServices.store, client: WatchServices.client).signIn() },
        reply: { [weak self] in self?.send($0) },
        accountChanged: { WatchState.shared.reload() },
        // The account is wiped at once, so the iPhone retries a removal that
        // does not complete (the PBX answers 204 or 404 when it is done).
        unregister: { deviceId, jwt, apiUrl in
            Task { _ = try? await WatchServices.client(apiUrl).unregisterDevice(jwt: jwt, deviceId: deviceId) }
        },
        retryRemovals: {
            await WatchRemovalRetry(store: WatchServices.store, unregister: { deviceId, apiUrl in
                try await WatchServices.session.authorized {
                    try await WatchServices.client(apiUrl).unregisterDevice(jwt: $0, deviceId: deviceId)
                }
            }).run()
        })

    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    func activate() {
        guard let session else { return }
        session.delegate = self
        session.activate()
    }

    /// WCSession.transferUserInfo: queued, delivered even when the iPhone app
    /// isn't running.
    func send(_ message: [String: Any]) {
        session?.transferUserInfo(message)
    }

    /// Aria came to the front: an unpaired watch may ask the iPhone again.
    @MainActor func becameActive() {
        setupAsk.becameActive()
        askPhoneToSetUpIfNeeded()
    }

    /// An unpaired watch asks the iPhone to show its "Use Aria on your Apple
    /// Watch?" card. Holds no account; the iPhone never pairs without a tap.
    @MainActor func askPhoneToSetUpIfNeeded() {
        guard let session, session.activationState == .activated else { return }
        let unpaired = WatchState.shared.status == .unpaired
        guard setupAsk.evaluate(unpaired: unpaired, reachable: session.isReachable) else { return }
        session.sendMessage(WatchSetupRequest.message(), replyHandler: nil) { [weak self] _ in
            DispatchQueue.main.async { self?.setupAsk.sendFailed() }
        }
    }

    /// Sign in again if the last attempt failed for the network.
    @MainActor func retrySignInIfNeeded() {
        enqueue { await $0.retrySignInIfNeeded() }
    }

    @MainActor private func enqueue(_ work: @escaping (WatchPairingHandler) async -> Void) {
        let previous = pairing
        let handler = handler
        pairing = Task { @MainActor in
            await previous?.value
            await work(handler)
            WatchState.shared.reload()
        }
    }

    /// Queued behind any pair in flight, so an unpair lands after its sign-in.
    @MainActor private func applyState(_ context: [String: Any]) {
        guard !context.isEmpty else { return }
        enqueue { $0.handleState(context) }
    }

    // MARK: WCSessionDelegate (called on a background queue)

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        guard activationState == .activated else { return }
        let context = session.receivedApplicationContext
        DispatchQueue.main.async { [weak self] in
            self?.applyState(context)
            self?.askPhoneToSetUpIfNeeded()
        }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        DispatchQueue.main.async { [weak self] in
            self?.askPhoneToSetUpIfNeeded()
        }
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            self?.applyState(applicationContext)
        }
    }

    /// Pair messages and the phone's call outcomes, queued in arrival order:
    /// outcomes sent after a pair land after its wipe of another account.
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        switch userInfo["kind"] as? String {
        case WatchMessageKind.pair.rawValue:
            DispatchQueue.main.async { [weak self] in
                self?.enqueue { await $0.handlePair(userInfo) }
            }
        case WatchMessageKind.recentOutcomes.rawValue:
            DispatchQueue.main.async { [weak self] in
                self?.enqueue { $0.handleRecentOutcomes(userInfo) }
            }
        default:
            return
        }
    }
}
