import AVFoundation
import Foundation

// Ringback: the ringing tone the caller hears while the far end rings. The
// core starts media only once a call is answered and the PBX sends no early
// media, so without a local tone an outgoing call is silent until answered.
// Same behavior as the Android app (aria-android #78).

/// Pure decisions for the local ringback tone.
enum RingbackPolicy {
    /// Ringback plays while any call this phone placed is ringing at the far
    /// end (not answered, not ended) and the user is listening to it: not
    /// while they talk on another call. A held call resumed while the second
    /// call still rings out has the user's ear, and the tone would play over
    /// its audio; it comes back when that call is held again.
    static func shouldPlay(_ calls: [ActiveCall]) -> Bool {
        calls.contains(where: wantsRingback) && !calls.contains { $0.isConnected && !$0.isOnHold }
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

/// Runs an action later on the caller's queue.
protocol RingbackScheduler {
    /// Runs `action` after `delay`; the returned closure cancels it if it has
    /// not run yet.
    func schedule(after delay: TimeInterval, _ action: @escaping () -> Void) -> () -> Void
}

/// Schedules on the main queue, where `CallManager` changes its calls.
struct MainQueueRingbackScheduler: RingbackScheduler {
    func schedule(after delay: TimeInterval, _ action: @escaping () -> Void) -> () -> Void {
        let work = DispatchWorkItem(block: action)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return { work.cancel() }
    }
}

/// Starts the tone `startDelay` after ringback becomes wanted and stops it
/// (or cancels the pending start) as soon as it no longer is, whatever
/// updates come in between. One start attempt per ringing period: a tone
/// that fails to start is not retried on every update.
///
/// The delay is there because the core reports `Ringing` for an outgoing
/// call as soon as it dials, before the far end sends 180 or 183
/// (aria-mobile-core #29). A call that fails at once (busy, not found,
/// unreachable) must not ring first; a call that really rings loses only the
/// first moment of the tone.
final class RingbackController {
    /// How long after dialing the tone starts: longer than an instant
    /// failure takes to come back.
    static let startDelay: TimeInterval = 1.5

    private let output: RingbackOutput
    private let scheduler: RingbackScheduler
    private let startDelay: TimeInterval

    /// Ringback is wanted (an outgoing call is ringing).
    private(set) var wanted = false
    /// The tone is playing.
    private(set) var playing = false
    /// Cancels the delayed start, while one is pending.
    private var cancelPendingStart: (() -> Void)?

    init(
        output: RingbackOutput,
        scheduler: RingbackScheduler = MainQueueRingbackScheduler(),
        startDelay: TimeInterval = RingbackController.startDelay
    ) {
        self.output = output
        self.scheduler = scheduler
        self.startDelay = startDelay
    }

    func update(shouldPlay: Bool) {
        guard shouldPlay != wanted else { return }
        wanted = shouldPlay
        if shouldPlay {
            cancelPendingStart = scheduler.schedule(after: startDelay) { [weak self] in
                guard let self = self else { return }
                self.cancelPendingStart = nil
                if self.wanted { self.playing = self.output.startRingback() }
            }
        } else {
            cancelPendingStart?()
            cancelPendingStart = nil
            if playing {
                playing = false
                output.stopRingback()
            }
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
