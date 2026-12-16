@preconcurrency import AVFoundation
import CoreImage
import VideoToolbox

/// Explicit preview and sharing are separate operations. Closing the gate
/// invalidates every pending encoder callback even if sharing is re-enabled.
final class CameraGate: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var sharing = false
    private var retired = false

    func set(_ enabled: Bool, for session: VideoSessionProtocol) -> Bool {
        lock.withLock {
            guard !retired else { return false }
            epoch &+= 1
            sharing = session.setSending(enabled: enabled) && enabled
            return sharing
        }
    }

    var closed: Bool { lock.withLock { retired } }

    func retire(_ session: VideoSessionProtocol) {
        lock.withLock {
            guard !retired else { return }
            retired = true
            epoch &+= 1
            if sharing { _ = session.setSending(enabled: false) }
            sharing = false
        }
    }

    func ticket() -> UInt64? { lock.withLock { sharing ? epoch : nil } }

    func submit(_ ticket: UInt64, at us: UInt64, data: Data, to session: VideoSessionProtocol) -> Bool {
        lock.withLock {
            guard sharing, epoch == ticket else { return false }
            return session.sendFrame(data: data, captureTimeUs: us)
        }
    }
}

/// Single queue for capture configuration, pixels and codec submission.
/// Two frames can be in flight. The audio session is owned by CallKit.
final class CameraSender: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let capture = AVCaptureSession()
    let gate = CameraGate()
    private let queue = DispatchQueue(label: "aria.video.camera", qos: .userInitiated)
    private let budget = DispatchSemaphore(value: 2)
    private let session: VideoSessionProtocol
    private let failed: @Sendable () -> Void
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var compressor: VTCompressionSession?
    private var size = CGSize.zero
    private var lastTime: UInt64 = 0
    private var lastTicket: UInt64?
    private var forceKeyframe = true
    private var output: AVCaptureVideoDataOutput?
    private var observers: [NSObjectProtocol] = []
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?

    init(session: VideoSessionProtocol, failed: @escaping @Sendable () -> Void) {
        self.session = session
        self.failed = failed
        super.init()
        capture.automaticallyConfiguresApplicationAudioSession = false
    }

    func preview(front: Bool, ready: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            stopOnQueue()
            guard !gate.closed else { return }
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video,
                                                        position: front ? .front : .back),
                  let input = try? AVCaptureDeviceInput(device: device) else { ready(false); return }
            capture.beginConfiguration()
            guard capture.canAddInput(input) else { capture.commitConfiguration(); ready(false); return }
            capture.addInput(input)
            if capture.canSetSessionPreset(.hd1280x720) { capture.sessionPreset = .hd1280x720 }
            let stream = AVCaptureVideoDataOutput()
            stream.alwaysDiscardsLateVideoFrames = true
            stream.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:
                                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            guard capture.canAddOutput(stream) else {
                capture.commitConfiguration()
                stopOnQueue()
                ready(false)
                return
            }
            output = stream
            capture.addOutput(stream)
            stream.setSampleBufferDelegate(self, queue: queue)
            if let connection = stream.connection(with: .video) {
                let rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
                rotationCoordinator = rotation
                let angle = rotation.videoRotationAngleForHorizonLevelCapture
                if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
                rotationObservation = rotation.observe(\.videoRotationAngleForHorizonLevelCapture, options: .new) {
                    [weak self] _, change in
                    guard let angle = change.newValue else { return }
                    self?.updateAngle(angle)
                }
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
            }
            if device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 24 && $0.maxFrameRate >= 24 }),
               (try? device.lockForConfiguration()) != nil {
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 24)
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 24)
                device.unlockForConfiguration()
            }
            capture.commitConfiguration()
            guard !gate.closed else { stopOnQueue(); return }
            for name in [AVCaptureSession.wasInterruptedNotification, AVCaptureSession.runtimeErrorNotification] {
                observers.append(NotificationCenter.default.addObserver(
                    forName: name, object: capture, queue: nil
                ) { [weak self] _ in self?.failed() })
            }
            capture.startRunning()
            ready(capture.isRunning)
        }
    }

    private func updateAngle(_ angle: CGFloat) {
        queue.async { [self] in
            guard !gate.closed, let connection = output?.connection(with: .video),
                  connection.isVideoRotationAngleSupported(angle) else { return }
            connection.videoRotationAngle = angle
            forceKeyframe = true
        }
    }

    func stop() {
        gate.retire(session)
        queue.async { [self] in stopOnQueue() }
    }

    private func stopOnQueue() {
        rotationObservation?.invalidate()
        rotationObservation = nil
        rotationCoordinator = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        output?.setSampleBufferDelegate(nil, queue: nil)
        if capture.isRunning { capture.stopRunning() }
        for input in capture.inputs { capture.removeInput(input) }
        for output in capture.outputs { capture.removeOutput(output) }
        output = nil
        if let compressor { VTCompressionSessionInvalidate(compressor); self.compressor = nil }
        lastTime = 0
        forceKeyframe = true
    }

    static func makeEncoder(width: Int32, height: Int32) -> VTCompressionSession? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        var value: VTCompressionSession?
        guard VTCompressionSessionCreate(
            allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &value
        ) == noErr, let value else { return nil }
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Baseline_3_1,
            kVTCompressionPropertyKey_AverageBitRate: 480_000,
            kVTCompressionPropertyKey_ExpectedFrameRate: 24,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 48
        ]
        guard VTSessionSetProperties(value, propertyDictionary: properties as CFDictionary) == noErr,
              VTCompressionSessionPrepareToEncodeFrames(value) == noErr else {
            VTCompressionSessionInvalidate(value)
            return nil
        }
        return value
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard output === self.output, let ticket = gate.ticket(), let source = sampleBuffer.imageBuffer else { return }
        let time = sampleBuffer.presentationTimeStamp
        guard time.isNumeric, time.seconds >= 0 else { return }
        let us = UInt64(time.seconds * 1_000_000)
        guard us > lastTime, us - lastTime >= 40_000 else { return }
        if lastTicket != ticket {
            // A frame already in the capture delegate queue may predate the tap.
            lastTicket = ticket
            forceKeyframe = true
            return
        }
        let info = session.info()
        guard !info.ended, info.sending, !info.paused else { failed(); return }
        let landscape = CVPixelBufferGetWidth(source) >= CVPixelBufferGetHeight(source)
        let target = landscape ? CGSize(width: 640, height: 360) : CGSize(width: 360, height: 640)
        if compressor == nil || target != size {
            if let compressor { VTCompressionSessionInvalidate(compressor) }
            size = target
            forceKeyframe = true
            compressor = Self.makeEncoder(width: Int32(size.width), height: Int32(size.height))
        }
        guard let compressor, let pool = VTCompressionSessionGetPixelBufferPool(compressor) else {
            failed()
            return
        }
        guard budget.wait(timeout: .now()) == .success else { return }
        var image: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &image) == kCVReturnSuccess, let image else {
            budget.signal()
            return
        }
        let frame = CIImage(cvPixelBuffer: source)
        let scale = max(size.width / frame.extent.width, size.height / frame.extent.height)
        let resized = frame.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let centered = resized.transformed(by: CGAffineTransform(translationX: size.width / 2 - resized.extent.midX,
                                                                 y: size.height / 2 - resized.extent.midY))
        context.render(centered, to: image, bounds: CGRect(origin: .zero, size: size), colorSpace: nil)
        let refresh = session.takeKeyframeRequest() || forceKeyframe
        let options = refresh ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        lastTime = us
        forceKeyframe = false
        let status = VTCompressionSessionEncodeFrame(
            compressor, imageBuffer: image, presentationTimeStamp: time,
            duration: CMTime(value: 1, timescale: 24), frameProperties: options, infoFlagsOut: nil
        ) { [weak self, budget] result, _, sample in
            defer { budget.signal() }
            guard let self, self.gate.ticket() == ticket else { return }
            guard result == noErr, let sample, let accessUnit = H264Frames.encode(sample),
                  self.gate.submit(ticket, at: us, data: accessUnit, to: self.session) else {
                self.queue.async { self.forceKeyframe = true }
                return
            }
        }
        if status != noErr {
            budget.signal()
            forceKeyframe = true
        }
    }
}
