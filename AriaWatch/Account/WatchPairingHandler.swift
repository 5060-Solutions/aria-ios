import AriaKit
import Foundation

/// Applies what the iPhone sends: pair messages, the pairing state and the
/// phone's call outcomes.
///
/// Messages hold the SIP password: never log them.
struct WatchPairingHandler {
    let store: WatchAccountStore
    let signIn: () async -> WatchSignInResult
    let reply: ([String: Any]) -> Void
    /// The held account was wiped for another one: the screens drop the old
    /// account's state before the new one signs in.
    let accountChanged: @MainActor () -> Void
    /// Best effort, with the JWT read before the wipe; a 404 is fine.
    let unregister: (_ deviceId: String, _ jwt: String, _ apiUrl: String) -> Void
    /// Pending removals for the held account, tried on every activation.
    let retryRemovals: () async -> Void

    init(store: WatchAccountStore, signIn: @escaping () async -> WatchSignInResult,
         reply: @escaping ([String: Any]) -> Void,
         accountChanged: @escaping @MainActor () -> Void = {},
         unregister: @escaping (_ deviceId: String, _ jwt: String, _ apiUrl: String) -> Void = { _, _, _ in },
         retryRemovals: @escaping () async -> Void = {}) {
        self.store = store
        self.signIn = signIn
        self.reply = reply
        self.accountChanged = accountChanged
        self.unregister = unregister
        self.retryRemovals = retryRemovals
    }

    func handlePair(_ message: [String: Any]) async {
        guard let payload = WatchAccountPayload.from(message: message) else { return }
        let generation = payload.generation
        // The pair already applied, delivered again: nothing to do or answer.
        if generation == store.heldGeneration { return }
        guard WatchPairingRules.accept(payload, lastUnpairedGeneration: store.lastUnpairedGeneration,
                                       heldGeneration: store.heldGeneration) else {
            send(WatchPairResult(generation: generation, deviceId: nil, error: .rejected))
            return
        }
        // A refused re-login removes the password but leaves the ids, glance
        // and files: the stored identity still says whose they are.
        if WatchPairingRules.needsWipeBefore(payload, held: store.heldIdentity) {
            store.wipe()
            await accountChanged()
        }
        store.save(payload)
        store.heldGeneration = generation
        store.needsPairing = false
        await signInAndReply(generation: generation)
    }

    /// An account kept after a network failure: try again (on launch and
    /// whenever the app becomes active).
    func retrySignInIfNeeded() async {
        await retryRemovals()
        guard store.account != nil, store.jwt == nil, !store.needsPairing,
              let generation = store.heldGeneration else { return }
        await signInAndReply(generation: generation)
    }

    func handleState(_ context: [String: Any]) {
        guard let state = WatchPairingState.from(context: context),
              WatchPairingRules.mustWipe(state, heldGeneration: store.heldGeneration) else { return }
        // The phone may never have learned the device (its answer was lost):
        // remove it here too, with the session read before the wipe.
        if let deviceId = store.pbxDeviceId, let jwt = store.jwt, !jwt.isEmpty,
           let apiUrl = store.account?.apiUrl {
            unregister(deviceId, jwt, apiUrl)
        }
        store.wipe()
        store.lastUnpairedGeneration = max(store.lastUnpairedGeneration, state.generation)
    }

    /// The phone's outcomes for the calls in Recents: the newest replace the
    /// last. Read for the held account only (`heldAccountOutcomes`).
    func handleRecentOutcomes(_ message: [String: Any]) {
        guard let outcomes = WatchRecentOutcomes.from(message: message) else { return }
        store.recentOutcomes = outcomes
    }

    private func signInAndReply(generation: Int64) async {
        let result = await signIn()
        guard store.heldGeneration == generation else {
            // Unpaired (or replaced) while signing in: the unpair wins. Drop
            // whatever the sign-in wrote after it, and don't answer.
            if store.heldGeneration == nil { store.wipe() }
            return
        }
        switch result {
        case .signedIn(let deviceId):
            send(WatchPairResult(generation: generation, deviceId: deviceId, error: nil))
        case .needsPairing:
            store.wipe()
            send(WatchPairResult(generation: generation, deviceId: nil, error: .signInFailed))
        case .network:
            send(WatchPairResult(generation: generation, deviceId: nil, error: .network))
        }
    }

    private func send(_ result: WatchPairResult) {
        guard let message = try? result.message() else { return }
        reply(message)
    }
}
