/// Decides when the unpaired watch asks the iPhone to set it up:
/// once each time Aria comes to the front on the watch, as soon as the iPhone
/// is reachable. Only the state at that moment counts, so a watch the iPhone
/// unpairs while Aria is open does not ask right back. The iPhone sets the
/// watch up on its own when automatic setup is on and the person did not
/// decline this watch; otherwise it shows its card for a tap.
struct WatchSetupAsk {
    /// This opening was already considered.
    private var settled = false

    /// Aria came to the front on the watch.
    mutating func becameActive() {
        settled = false
    }

    /// True to send the request now.
    mutating func evaluate(unpaired: Bool, reachable: Bool) -> Bool {
        guard !settled, reachable else { return false }
        settled = true
        return unpaired
    }

    /// The message did not reach the iPhone: the next chance asks again.
    mutating func sendFailed() {
        settled = false
    }
}
