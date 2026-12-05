import AriaKit
import Foundation

/// Applies what the iPhone sends: pair messages and the pairing state.
///
/// Messages hold the SIP password: never log them.
struct WatchPairingHandler {
    let store: WatchAccountStore
    let signIn: () async -> WatchSignInResult
    let reply: ([String: Any]) -> Void

    init(store: WatchAccountStore, signIn: @escaping () async -> WatchSignInResult,
         reply: @escaping ([String: Any]) -> Void) {
        self.store = store
        self.signIn = signIn
        self.reply = reply
    }

    func handlePair(_ message: [String: Any]) async {
        guard let payload = WatchAccountPayload.from(message: message) else { return }
        let generation = payload.generation
        guard WatchPairingRules.accept(payload, lastUnpairedGeneration: store.lastUnpairedGeneration) else {
            send(WatchPairResult(generation: generation, deviceId: nil, error: .rejected))
            return
        }
        if WatchPairingRules.needsWipeBefore(payload, held: store.account) {
            store.wipe()
        }
        store.save(payload)
        store.heldGeneration = generation
        store.needsPairing = false
        await signInAndReply(generation: generation)
    }

    /// An account kept after a network failure: try again (on launch and
    /// whenever the app becomes active).
    func retrySignInIfNeeded() async {
        guard store.account != nil, store.jwt == nil, !store.needsPairing,
              let generation = store.heldGeneration else { return }
        await signInAndReply(generation: generation)
    }

    func handleState(_ context: [String: Any]) {
        guard let state = WatchPairingState.from(context: context),
              WatchPairingRules.mustWipe(state, heldGeneration: store.heldGeneration) else { return }
        store.wipe()
        store.lastUnpairedGeneration = max(store.lastUnpairedGeneration, state.generation)
    }

    private func signInAndReply(generation: Int64) async {
        switch await signIn() {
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
