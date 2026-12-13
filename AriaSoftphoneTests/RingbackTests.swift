import AriaKit
import AVFoundation
import XCTest
@testable import AriaSoftphone

/// Ringback on outgoing calls: when it is wanted, the delay before it starts,
/// how it stops, and the tone itself.
final class RingbackTests: XCTestCase {

    /// Records what the controller asked of the tone.
    private final class FakeOutput: RingbackOutput {
        var startSucceeds = true
        var events: [String] = []
        var playing = false

        func startRingback() -> Bool {
            events.append("start")
            playing = startSucceeds
            return startSucceeds
        }

        func stopRingback() {
            events.append("stop")
            playing = false
        }
    }

    /// A clock the test moves by hand; runs what falls due.
    private final class FakeScheduler: RingbackScheduler {
        private struct Task {
            let id: Int
            let due: TimeInterval
            let action: () -> Void
        }

        var now: TimeInterval = 0
        private var tasks: [Task] = []
        private var nextId = 0

        var pending: Int { tasks.count }

        func schedule(after delay: TimeInterval, _ action: @escaping () -> Void) -> () -> Void {
            nextId += 1
            let id = nextId
            tasks.append(Task(id: id, due: now + delay, action: action))
            return { [weak self] in self?.tasks.removeAll { $0.id == id } }
        }

        func advance(_ seconds: TimeInterval) {
            now += seconds
            while let task = tasks.filter({ $0.due <= now + 1e-9 }).min(by: { $0.due < $1.due }) {
                tasks.removeAll { $0.id == task.id }
                task.action()
            }
        }
    }

    private var output: FakeOutput!
    private var clock: FakeScheduler!
    private var controller: RingbackController!
    private let delay = RingbackController.startDelay

    override func setUp() {
        super.setUp()
        output = FakeOutput()
        clock = FakeScheduler()
        controller = RingbackController(output: output, scheduler: clock)
    }

    // MARK: - Calls

    private enum Phase { case dialing, ringing, answered, ended }

    private func outgoing(_ phase: Phase) -> ActiveCall {
        var call = ActiveCall(
            uuid: UUID(), callToken: nil, remoteUri: "1002", remoteName: nil,
            direction: .outbound, state: .connecting
        )
        call.engineCallId = "out-1"
        switch phase {
        case .dialing:
            break
        case .ringing:
            call.isRinging = true
        case .answered:
            call.isRinging = true
            call.callId = "out-1"
            call.connectedAt = Date()
            call.state = .connected
        case .ended:
            call.isRinging = true
            call.state = .ended
        }
        return call
    }

    private func incoming(state: ActiveCall.ActiveCallState = .incoming) -> ActiveCall {
        var call = ActiveCall(
            uuid: UUID(), callToken: "tok", remoteUri: "1003", remoteName: nil,
            direction: .inbound, state: state
        )
        // Even if the core ever said ringing for it.
        call.isRinging = true
        return call
    }

    /// Publishes one outgoing call phase (nil: no call), as `CallManager`
    /// does on every change to its calls.
    private func publish(_ phase: Phase?) {
        let calls = phase.map { [outgoing($0)] } ?? []
        controller.update(shouldPlay: RingbackPolicy.shouldPlay(calls))
    }

    /// Publishes each phase, then lets the start delay pass.
    private func drive(_ phases: Phase?...) {
        for phase in phases {
            publish(phase)
            clock.advance(delay)
        }
    }

    // MARK: - Policy

    func testPlaysOnlyForAnOutgoingCallThatIsRinging() {
        XCTAssertTrue(RingbackPolicy.shouldPlay([outgoing(.ringing)]))
        XCTAssertFalse(RingbackPolicy.shouldPlay([outgoing(.dialing)]))
        XCTAssertFalse(RingbackPolicy.shouldPlay([outgoing(.answered)]))
        XCTAssertFalse(RingbackPolicy.shouldPlay([outgoing(.ended)]))
        XCTAssertFalse(RingbackPolicy.shouldPlay([]))
    }

    func testNeverPlaysForAnIncomingCall() {
        XCTAssertFalse(RingbackPolicy.shouldPlay([incoming()]))
        XCTAssertFalse(RingbackPolicy.shouldPlay([incoming(state: .connecting)]))
    }

    func testNeverPlaysForACallMovedHere() {
        // An incoming move, then each mark of a moved call on its own, on an
        // outgoing call that would otherwise ring.
        var moved = incoming(state: .connecting)
        moved.movedFromLabel = "Desk phone"
        moved.originalStartedAt = Date()
        XCTAssertFalse(RingbackPolicy.shouldPlay([moved]))
        var fromDevice = outgoing(.ringing)
        fromDevice.movedFromLabel = "Desk phone"
        XCTAssertFalse(RingbackPolicy.shouldPlay([fromDevice]))
        var startedElsewhere = outgoing(.ringing)
        startedElsewhere.originalStartedAt = Date()
        XCTAssertFalse(RingbackPolicy.shouldPlay([startedElsewhere]))
    }

    func testNeverPlaysForAPulledCall() {
        let pbxCall = UserCall(
            id: "c1", state: "active", direction: "inbound",
            remote: .init(number: "+13035550100", name: "Ada"),
            startedAt: Date(),
            device: .init(registrationId: "r-desk", label: "Desk phone", userAgent: nil, transport: nil),
            sipCallId: "abc@pbx"
        )
        var pull = CallManager.pullCall(for: pbxCall, uuid: UUID(), engineCallId: "out-2")
        pull.isRinging = true
        XCTAssertFalse(RingbackPolicy.shouldPlay([pull]))
        // The pull mark alone is enough.
        var pullOnly = outgoing(.ringing)
        pullOnly.pullCallId = "c1"
        XCTAssertFalse(RingbackPolicy.shouldPlay([pullOnly]))
    }

    func testNeverPlaysForTheLegThatRingsThisPhoneForACallFromAnotherDevice() {
        // Answered (inactive) and waiting for the PBX's refer.
        let target = OriginateTarget(id: UUID().uuidString.lowercased(), to: "1002")
        var leg = incoming(state: .connecting)
        leg.originate = target
        XCTAssertFalse(RingbackPolicy.shouldPlay([leg]))
        var outbound = outgoing(.ringing)
        outbound.originate = target
        XCTAssertFalse(RingbackPolicy.shouldPlay([outbound]))
    }

    func testNeverPlaysOnceConnectedEvenBeforeTheStateCatchesUp() {
        var call = outgoing(.ringing)
        call.connectedAt = Date()
        XCTAssertFalse(RingbackPolicy.shouldPlay([call]))
    }

    func testPlaysForASecondCallRingingWhileTheFirstIsHeld() {
        var held = incoming(state: .onHold)
        held.connectedAt = Date()
        held.isOnHold = true
        XCTAssertTrue(RingbackPolicy.shouldPlay([held, outgoing(.ringing)]))
    }

    func testDoesNotPlayWhileTheUserTalksOnAnotherCall() {
        // The held call was resumed while the second call still rings out:
        // the user is listening to the resumed call, and the tone would play
        // over its audio.
        var talking = incoming(state: .connected)
        talking.connectedAt = Date()
        XCTAssertFalse(RingbackPolicy.shouldPlay([talking, outgoing(.ringing)]))
    }

    /// The first call, connected and held (`held`) or talking.
    private func firstCall(held: Bool) -> ActiveCall {
        var call = incoming(state: held ? .onHold : .connected)
        call.isRinging = false
        call.callId = "in-1"
        call.connectedAt = Date()
        call.isOnHold = held
        return call
    }

    func testResumingAHeldCallAndHoldingItAgainBringsRingbackBack() {
        // End to end with the real bridge (no engine: it keeps the request
        // and its suppression, which is what decides whether the tone plays).
        let bridge = iOSAudioBridge()
        controller = RingbackController(output: bridge, scheduler: clock)
        let ringing = outgoing(.ringing)
        func publish(firstHeld: Bool) {
            controller.update(shouldPlay: RingbackPolicy.shouldPlay([firstCall(held: firstHeld), ringing]))
        }
        var toneOn: Bool { bridge.ringbackRequested && !bridge.ringbackSuppressed }

        publish(firstHeld: true)
        clock.advance(delay)
        XCTAssertTrue(toneOn, "the second call rings out while the first is held")

        // The user resumes the first call; its audio starts.
        publish(firstHeld: false)
        bridge.onPlaybackAudio(samples: [Int16](repeating: 100, count: 160), sampleRate: 8000)
        clock.advance(delay)
        XCTAssertFalse(toneOn, "no ringback over the resumed call")

        // The user holds it again: the second call is still ringing.
        publish(firstHeld: true)
        clock.advance(delay)
        XCTAssertTrue(toneOn, "ringback comes back for the call still ringing")

        bridge.stopRingback()
    }

    // MARK: - Controller

    func testStartsOnlyAfterTheDelayOnceRinging() {
        publish(.ringing)
        clock.advance(delay - 0.001)
        XCTAssertFalse(output.playing)
        XCTAssertEqual(output.events, [])
        clock.advance(0.001)
        XCTAssertTrue(output.playing)
        XCTAssertTrue(controller.playing)
        XCTAssertEqual(output.events, ["start"])
    }

    func testACallThatFailsAtOnceNeverRings() {
        // The core reports ringing at dial time; busy, 404 or unreachable
        // come back well inside the delay.
        publish(.ringing)
        clock.advance(0.3)
        publish(nil)
        clock.advance(10 * delay)
        XCTAssertEqual(output.events, [])
        XCTAssertFalse(controller.playing)
        XCTAssertEqual(clock.pending, 0)
    }

    func testACallAnsweredInsideTheDelayNeverRings() {
        publish(.ringing)
        clock.advance(delay / 2)
        publish(.answered)
        clock.advance(10 * delay)
        XCTAssertEqual(output.events, [])
    }

    func testACallHungUpInsideTheDelayNeverRings() {
        publish(.ringing)
        clock.advance(delay / 2)
        publish(.ended)
        clock.advance(10 * delay)
        XCTAssertEqual(output.events, [])
    }

    func testStopsAtOnceWhenAnswered() {
        drive(.dialing, .ringing)
        XCTAssertTrue(output.playing)
        publish(.answered)
        // No delay on the way out.
        XCTAssertFalse(output.playing)
        XCTAssertFalse(controller.playing)
        XCTAssertEqual(output.events, ["start", "stop"])
    }

    func testStopsAtOnceWhenTheCallEndsOrIsHungUpWhileRinging() {
        drive(.ringing)
        publish(nil)
        XCTAssertFalse(output.playing)
        XCTAssertEqual(output.events, ["start", "stop"])
    }

    func testRepeatedRingingUpdatesDoNotRestartTheToneOrTheDelay() {
        // Mute, route and other changes republish the same ringing call.
        publish(.ringing)
        clock.advance(delay - 0.1)
        publish(.ringing)
        clock.advance(0.1)
        XCTAssertTrue(output.playing)
        drive(.ringing, .ringing)
        XCTAssertEqual(output.events, ["start"])
    }

    func testNeverPlaysForACallThatFailsBeforeRinging() {
        drive(.dialing, nil)
        XCTAssertEqual(output.events, [])
    }

    func testAToneThatFailsToStartIsNotRetriedOnEveryUpdate() {
        output.startSucceeds = false
        drive(.ringing, .ringing)
        XCTAssertFalse(controller.playing)
        XCTAssertEqual(output.events, ["start"])
        // Nothing to stop when it never started.
        drive(.answered)
        XCTAssertEqual(output.events, ["start"])
    }

    func testARedialRingsAgain() {
        drive(.ringing, nil, .dialing, .ringing)
        XCTAssertTrue(output.playing)
        XCTAssertEqual(output.events, ["start", "stop", "start"])
    }

    func testARedialInsideTheDelayWaitsItsOwnDelay() {
        publish(.ringing)
        clock.advance(delay - 0.1)
        publish(nil)
        publish(.ringing)
        clock.advance(0.1)
        XCTAssertEqual(output.events, [], "the first dial's start was canceled")
        clock.advance(delay - 0.1)
        XCTAssertEqual(output.events, ["start"])
    }

    func testIncomingAndMovedCallsNeverStartTheTone() {
        var moved = incoming(state: .connecting)
        moved.movedFromLabel = "Desk phone"
        for calls in [[incoming()], [incoming(state: .connecting)], [moved]] {
            controller.update(shouldPlay: RingbackPolicy.shouldPlay(calls))
            clock.advance(10 * delay)
        }
        XCTAssertEqual(output.events, [])
    }

    // MARK: - Audio bridge

    func testBridgeKeepsARequestMadeBeforeTheSessionIsActive() {
        let bridge = iOSAudioBridge()
        // CallKit has not activated the session: no engine yet.
        XCTAssertTrue(bridge.startRingback())
        XCTAssertTrue(bridge.ringbackRequested)
        XCTAssertFalse(bridge.isRingbackPlaying)
        // A deactivation (an interruption) keeps the request for the next
        // activation.
        bridge.stop()
        XCTAssertTrue(bridge.ringbackRequested)
        bridge.stopRingback()
        XCTAssertFalse(bridge.ringbackRequested)
    }

    func testBridgeSilencesRingbackOnceCallAudioArrives() {
        let bridge = iOSAudioBridge()
        _ = bridge.startRingback()
        bridge.onPlaybackAudio(samples: [], sampleRate: 8000)
        XCTAssertFalse(bridge.ringbackSuppressed, "no audio yet")
        bridge.onPlaybackAudio(samples: [Int16](repeating: 100, count: 160), sampleRate: 8000)
        XCTAssertTrue(bridge.ringbackSuppressed)
        XCTAssertFalse(bridge.isRingbackPlaying)
        // The next call's request plays again.
        bridge.stopRingback()
        _ = bridge.startRingback()
        XCTAssertFalse(bridge.ringbackSuppressed)
        bridge.stopRingback()
    }

    // MARK: - Tone

    func testToneIsTwoSecondsOfFourFortyAndFourEightyThenFourOfSilence() {
        let rate = 8000.0
        let cycle = RingbackTone.cycle(sampleRate: rate)
        XCTAssertEqual(cycle.count, 48_000)
        let on = Array(cycle[0..<16_000])
        let off = cycle[16_000...]
        XCTAssertTrue(off.allSatisfy { $0 == 0 })
        XCTAssertLessThanOrEqual(on.map(abs).max() ?? 1, RingbackTone.level + 1e-6)
        XCTAssertGreaterThan(on.map(abs).max() ?? 0, RingbackTone.level * 0.9)
        // Starts and ends without a click.
        XCTAssertEqual(on.first ?? 1, 0, accuracy: 1e-6)
        XCTAssertLessThan(abs(on.last ?? 1), 0.001)
        // 440 Hz and 480 Hz carry the burst; 400 Hz and 520 Hz do not.
        let middle = Array(on[4000..<12_000])
        let at440 = magnitude(middle, at: 440, rate: rate)
        let at480 = magnitude(middle, at: 480, rate: rate)
        XCTAssertGreaterThan(at440, 20 * magnitude(middle, at: 400, rate: rate))
        XCTAssertGreaterThan(at480, 20 * magnitude(middle, at: 520, rate: rate))
        XCTAssertEqual(at440, at480, accuracy: at440 * 0.05)
    }

    func testToneBufferFillsEveryChannelAtThePlaybackRate() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(RingbackTone.buffer(format: format))
        XCTAssertEqual(buffer.frameLength, 288_000)
        XCTAssertEqual(buffer.format, format)
    }

    /// The magnitude of `frequency` in `samples` (a single DFT bin).
    private func magnitude(_ samples: [Float], at frequency: Double, rate: Double) -> Double {
        var real = 0.0
        var imaginary = 0.0
        for (index, sample) in samples.enumerated() {
            let angle = 2 * Double.pi * frequency * Double(index) / rate
            real += Double(sample) * cos(angle)
            imaginary += Double(sample) * sin(angle)
        }
        return (real * real + imaginary * imaginary).squareRoot()
    }
}
