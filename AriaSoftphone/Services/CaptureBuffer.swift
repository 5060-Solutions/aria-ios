import Foundation

/// Microphone samples waiting for the core's send loop.
///
/// The input tap appends converted samples; the core takes one frame per
/// `on_capture_audio` call. The two clocks never run at exactly the same
/// rate, and the core's send loop runs slightly slow, so the buffer creeps up
/// until it reaches its cap and stays there: whatever the cap holds is mic
/// latency for the rest of the call. Keeping the cap small keeps that delay
/// small; the oldest samples are dropped when it is exceeded, so the far end
/// always hears the most recent audio.
struct CaptureBuffer {
    /// The most audio the buffer holds, in seconds. 100 ms: five 20 ms frames,
    /// enough to ride out a late tap callback, short enough that a call never
    /// carries a noticeable delay.
    static let maxDuration: TimeInterval = 0.1

    /// The most samples the buffer holds at `sampleRate` (800 at 8 kHz,
    /// 1,600 at 16 kHz).
    static func maxSamples(sampleRate: Double) -> Int {
        Int(sampleRate * maxDuration)
    }

    private(set) var samples: [Int16] = []

    var count: Int { samples.count }

    /// Add samples captured at `sampleRate`, dropping the oldest beyond
    /// `maxDuration`.
    mutating func append<S: Sequence>(contentsOf newSamples: S, sampleRate: Double) where S.Element == Int16 {
        samples.append(contentsOf: newSamples)
        let limit = Self.maxSamples(sampleRate: sampleRate)
        if samples.count > limit {
            samples.removeFirst(samples.count - limit)
        }
    }

    /// The oldest `frameSize` samples, or an empty array while fewer are
    /// buffered (the core pads the frame with silence).
    mutating func take(_ frameSize: Int) -> [Int16] {
        guard frameSize > 0, samples.count >= frameSize else { return [] }
        let frame = Array(samples.prefix(frameSize))
        samples.removeFirst(frameSize)
        return frame
    }

    mutating func removeAll() {
        samples.removeAll()
    }
}
