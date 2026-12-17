import AVFoundation
import VideoToolbox
import XCTest
@testable import AriaSoftphone

final class CallVideoTests: XCTestCase {
    private func call(codec: String = "H264", port: UInt16 = 30004) -> ActiveCall {
        var phone = ActiveCall(uuid: UUID(), callToken: "offer", remoteUri: "alice", remoteName: nil,
                               direction: .inbound, state: .incoming)
        let sdp = ["v=0", "o=- 1 1 IN IP4 127.0.0.1", "s=-", "c=IN IP4 127.0.0.1", "t=0 0",
                   "m=audio 30000 RTP/AVP 0", "a=rtpmap:0 PCMU/8000", "a=sendrecv",
                   "m=video \(port) RTP/AVP 102", "a=rtpmap:102 \(codec)/90000",
                   "a=fmtp:102 packetization-mode=1;profile-level-id=42e01f", "a=sendrecv", ""].joined(separator: "\r\n")
        phone.offer = CallOffer(callToken: "offer", callerUri: "alice", callerName: nil, sdpOffer: sdp,
                                moveId: nil, holdReturnId: nil, holdReturnName: nil, originate: nil)
        return phone
    }

    func testIncomingVideoRequiresAnExplicitTapForThisCallKitAction() {
        let choice = UUID()
        var phone = call()
        XCTAssertTrue(phone.offersVideo)
        XCTAssertFalse(phone.acceptsVideo(action: choice, enabled: true))
        phone.videoAnswerAction = choice
        XCTAssertTrue(phone.acceptsVideo(action: choice, enabled: true))
        XCTAssertFalse(phone.acceptsVideo(action: choice, enabled: false))
        XCTAssertFalse(phone.acceptsVideo(action: UUID(), enabled: true))
        phone.isReturning = true
        XCTAssertFalse(phone.acceptsVideo(action: choice, enabled: true))
        XCTAssertFalse(call(port: 0).offersVideo)
        XCTAssertFalse(call(codec: "VP8").offersVideo)
    }

    func testServiceNumbersHoldAndConferenceCannotShareVideo() {
        XCTAssertFalse(CallVideo.mayDial("*11"))
        XCTAssertFalse(CallVideo.mayDial("#42"))
        XCTAssertFalse(CallVideo.mayDial("sip:*11@example.org"))
        XCTAssertFalse(CallVideo.mayDial("911"))
        XCTAssertFalse(CallVideo.mayDial(" "))
        XCTAssertTrue(CallVideo.mayDial("2001"))
        var phone = call()
        phone.state = .connected
        phone.connectedAt = Date()
        XCTAssertFalse(phone.videoEligible)
        phone.videoRequested = true
        XCTAssertTrue(phone.videoEligible)
        phone.isOnHold = true
        XCTAssertFalse(phone.videoEligible)
        phone.isOnHold = false
        phone.inConference = true
        XCTAssertFalse(phone.videoEligible)
        phone.inConference = false
        phone.isRecovering = true
        XCTAssertFalse(phone.videoEligible)
    }

    private final class Track: VideoSessionProtocol, @unchecked Sendable {
        var enabled = false
        var samples = 0
        func info() -> VideoInfo {
            VideoInfo(codec: .h264, encrypted: true, canSend: true, canReceive: true, sending: enabled,
                      paused: false, ended: false, sentPackets: 0, receivedPackets: 0, droppedFrames: 0)
        }
        func receiveFrame() -> VideoFrame? { nil }
        func requestKeyframe() {}
        func takeKeyframeRequest() -> Bool { false }
        func setSending(enabled: Bool) -> Bool { self.enabled = enabled; return true }
        func sendFrame(data: Data, captureTimeUs: UInt64) -> Bool {
            samples += 1
            return enabled
        }
    }

    func testPendingPicturesAreInvalidAfterStopEvenOnImmediateRestart() throws {
        let gate = CameraGate()
        let track = Track()
        XCTAssertNil(gate.ticket())
        XCTAssertTrue(gate.set(true, for: track))
        let first = try XCTUnwrap(gate.ticket())
        XCTAssertTrue(gate.submit(first, at: 0, data: Data([1]), to: track))
        _ = gate.set(false, for: track)
        XCTAssertNil(gate.ticket())
        XCTAssertFalse(gate.submit(first, at: 1, data: Data([2]), to: track))
        XCTAssertTrue(gate.set(true, for: track))
        XCTAssertFalse(gate.submit(first, at: 2, data: Data([3]), to: track))
        XCTAssertTrue(gate.submit(try XCTUnwrap(gate.ticket()), at: 3, data: Data([4]), to: track))
        XCTAssertEqual(track.samples, 2)
        gate.retire(track)
        XCTAssertTrue(gate.closed)
        XCTAssertFalse(track.enabled)
        XCTAssertFalse(gate.set(true, for: track))
        let newer = CameraGate()
        XCTAssertTrue(newer.set(true, for: track))
        gate.retire(track)
        XCTAssertTrue(track.enabled, "An old view must not stop a new share")
    }

    func testFramingIncludesParameterSetsWithIDREvenAfterSEI() throws {
        let avcc = Data([0,2,6,3, 0,2,0x65,1, 0,2,0x65,5])
        let sets = [Data([0x67,0x42,0xc0,0x1f]), Data([0x68,0xff])]
        let stream = try XCTUnwrap(H264Frames.annexB(avcc, lengthBytes: 2, parameterSets: sets))
        let units = try XCTUnwrap(H264Frames.units(stream))
        XCTAssertEqual(units, [Data([6,3])] + sets + [Data([0x65,1]), Data([0x65,5])])
        XCTAssertEqual(H264Frames.units(Data([0,0,1,0x41,1,0,0,1,0x41,2])),
                       [Data([0x41,1]), Data([0x41,2])])
        for broken in [Data(), Data([0,0,1]), Data([0,0,1,0xff]), Data([1,0,0,1,0x41]),
                       Data([0,0,1,0x41,0,0,1]), Data(repeating: 1, count: H264Frames.limit + 1)] {
            XCTAssertNil(H264Frames.units(broken))
        }
        for broken in [Data([0,0]), Data([0,2,1]), Data([0xff,0xff,1]), Data([0,1,0x80])] {
            XCTAssertNil(H264Frames.annexB(broken, lengthBytes: 2, parameterSets: []))
        }
    }

    /// Exercise real VideoToolbox with an artificial image. No AVCapture
    /// session, audio session or permission request is involved.
    func testNativeCodecRoundTrip() throws {
        let encoder = try XCTUnwrap(CameraSender.makeEncoder(width: 640, height: 360))
        defer { VTCompressionSessionInvalidate(encoder) }
        let pool = try XCTUnwrap(VTCompressionSessionGetPixelBufferPool(encoder))
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        for plane in 0..<CVPixelBufferGetPlaneCount(pixels) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane)
            let rows = CVPixelBufferGetHeightOfPlane(pixels, plane)
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, plane))
            for y in 0..<rows {
                memset(base.advanced(by: y * stride), plane == 0 ? (y < 180 ? 42 : 200) : 128, stride)
            }
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        let finished = expectation(description: "H264 decode")
        let status = VTCompressionSessionEncodeFrame(
            encoder, imageBuffer: pixels, presentationTimeStamp: .zero, duration: CMTime(value: 1, timescale: 24),
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary, infoFlagsOut: nil
        ) { error, _, encoded in
            XCTAssertEqual(error, noErr)
            guard let encoded, let bytes = H264Frames.encode(encoded) else {
                XCTFail("missing Annex B frame")
                finished.fulfill()
                return
            }
            var display = H264Display()
            guard let sample = display.sample(VideoFrame(data: bytes, timestamp: 90_000, keyframe: true)),
                  let format = sample.formatDescription else {
                XCTFail("invalid decoded access unit")
                finished.fulfill()
                return
            }
            var out: VTDecompressionSession?
            let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            let result = VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                                       imageBufferAttributes: attributes as CFDictionary,
                                                       outputCallback: nil, decompressionSessionOut: &out)
            XCTAssertEqual(result, noErr)
            guard let decoder = out else { finished.fulfill(); return }
            defer { VTDecompressionSessionInvalidate(decoder) }
            let decode = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
                status, _, image, _, _ in
                defer { finished.fulfill() }
                XCTAssertEqual(status, noErr)
                guard let image else { XCTFail("no decoded image"); return }
                XCTAssertEqual(CVPixelBufferGetWidth(image), 640)
                XCTAssertEqual(CVPixelBufferGetHeight(image), 360)
                CVPixelBufferLockBaseAddress(image, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
                guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { XCTFail("no luma"); return }
                let luma = base.assumingMemoryBound(to: UInt8.self)
                let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
                XCTAssertLessThan(luma[stride * 40 + 40], 70)
                XCTAssertGreaterThan(luma[stride * 290 + 40], 170)
            }
            XCTAssertEqual(decode, noErr)
            VTDecompressionSessionWaitForAsynchronousFrames(decoder)
        }
        XCTAssertEqual(status, noErr)
        VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
        wait(for: [finished], timeout: 5)
    }
}
