/// Decides when the unpaired watch asks the iPhone to show its setup card:
/// once each time Aria comes to the front on the watch, as soon as the iPhone
/// is reachable. Only the state at that moment counts, so a watch the iPhone
/// unpairs while Aria is open does not ask right back. Asking never pairs:
/// the person still taps Set Up on the iPhone.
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
