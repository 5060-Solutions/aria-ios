import AVFoundation
import Foundation

// The core distinguishes dialing, remote ringing and provisional audio.
// Only a bodyless 180 or 183 calls for a local tone.

/// Pure decisions for the local ringback tone.
enum RingbackPolicy {
    /// Ringback plays while any call this phone placed is ringing at the far
    /// end (not answered, not ended) and the user is listening to it: not
    /// while they talk on another call. A held call resumed while the second
    /// call still rings out has the user's ear, and the tone would play over
    /// its audio; it comes back when that call is held again.
    static func shouldPlay(_ calls: [ActiveCall]) -> Bool {
        calls.contains(where: wantsRingback) && !calls.contains {
            ($0.isConnected && !$0.isOnHold) || $0.hasEarlyMedia
        }
    }

    /// Whether `call` is one this phone dialed and is still ringing. Never an
    /// incoming call (the originate leg that rings this phone for a call from
    /// another device included), and never a call moved here or pulled with
    /// "Move here": that call is already talking on the other device.
    static func wantsRingback(_ call: ActiveCall) -> Bool {
        call.direction == .outbound
            && call.isRinging
            && call.state == .connecting
            && !call.isConnected
            && !call.isPull
            && call.movedFromLabel == nil
            && call.originalStartedAt == nil
            && call.originate == nil
    }
}

/// Plays and stops the tone itself.
protocol RingbackOutput: AnyObject {
    /// Starts the tone, looping until `stopRingback`. False when it could not
    /// be started.
    func startRingback() -> Bool

    /// Stops the tone. Safe to call when nothing is playing.
    func stopRingback()
}

/// One start attempt per transition to real ringing. A repeated SIP
/// response must neither interrupt the cadence nor retry a failed output.
final class RingbackController {
    private let output: RingbackOutput
    private(set) var wanted = false
    private(set) var playing = false

    init(output: RingbackOutput) {
        self.output = output
    }

    func update(shouldPlay: Bool) {
        guard shouldPlay != wanted else { return }
        wanted = shouldPlay
        if shouldPlay {
            playing = output.startRingback()
        } else if playing {
            playing = false
            output.stopRingback()
        }
    }
}

/// The North American ringback tone: 440 Hz and 480 Hz together, 2 s on,
/// 4 s off, generated here rather than shipped as a sound file.
enum RingbackTone {
    static let frequencies: [Double] = [440, 480]
    static let onDuration: TimeInterval = 2
    static let offDuration: TimeInterval = 4
    /// Peak level of the two tones together, of full scale: clear on the
    /// speaker, not harsh at the ear (about -14 dBFS).
    static let level: Float = 0.2
    /// Fade at each end of the burst, so it starts and stops without a click.
    static let fade: TimeInterval = 0.01

    /// One whole cycle (the burst, then the silence) at `sampleRate`: loop it
    /// for the cadence.
    static func cycle(sampleRate: Double) -> [Float] {
        let total = Int((sampleRate * (onDuration + offDuration)).rounded())
        let on = Int((sampleRate * onDuration).rounded())
        let fadeFrames = max(1, Int((sampleRate * fade).rounded()))
        var samples = [Float](repeating: 0, count: total)
        let perTone = Double(level) / Double(frequencies.count)
        for index in 0..<on {
            let time = Double(index) / sampleRate
            var value = 0.0
            for frequency in frequencies {
                value += sin(2 * .pi * frequency * time)
            }
            let edge = min(index, on - 1 - index)
            let gain = edge < fadeFrames ? 0.5 - 0.5 * cos(.pi * Double(edge) / Double(fadeFrames)) : 1
            samples[index] = Float(value * perTone * gain)
        }
        return samples
    }

    /// The cycle as a buffer in `format` (float, deinterleaved), the same
    /// sound on every channel.
    static func buffer(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else { return nil }
        let samples = cycle(sampleRate: format.sampleRate)
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channels = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            for channel in 0..<Int(format.channelCount) {
                channels[channel].update(from: source.baseAddress!, count: samples.count)
            }
        }
        return buffer
    }
}
