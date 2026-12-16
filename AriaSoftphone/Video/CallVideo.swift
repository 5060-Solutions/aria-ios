import AriaKit
@preconcurrency import AVFoundation
import SwiftUI

enum CallVideo {
    static let preference = "video.enableOneToOne"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: preference) }

    static func mayDial(_ number: String) -> Bool {
        let target = number.trimmingCharacters(in: .whitespacesAndNewlines)
        return !target.isEmpty && !target.contains("*") && !target.contains("#")
            && !EmergencyDialer.isEmergency(target)
    }
}

extension ActiveCall {
    var offersVideo: Bool {
        guard state == .incoming, let offer, originate == nil, holdReturnId == nil,
              offer.moveId == nil, offer.originate == nil, offer.holdReturnId == nil,
              offer.returning == nil, !isReturning, !isPull else { return false }
        return offeredVideoCodecs(sdp: offer.sdpOffer).contains(.h264)
    }

    func acceptsVideo(action: UUID, enabled: Bool) -> Bool {
        enabled && videoAnswerAction == action && offersVideo
    }

    var videoEligible: Bool {
        videoRequested && isConnected && state == .connected && !isOnHold && !isRecovering
            && !inConference && !isPull && originate == nil && !isReturning
    }
}

struct VideoSettingsSection: View {
    @AppStorage(CallVideo.preference) private var enabled = false
    var body: some View {
        SectionCard(
            title: Text("Video calls"),
            footer: Text("Adds a video option to the keypad and compatible incoming calls. Your camera stays off until you preview it. Sharing always needs a second tap.")
        ) {
            ToggleRow(title: "Allow video calls", systemImage: "video", isOn: $enabled)
                .accessibilityIdentifier("settings.videoCalls")
        }
    }
}

/// Owns the remote decode surface. A display that can't keep up requests a
/// refresh and drops the damaged chain instead of growing a second queue.
private final class VideoReceiver: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    private let render: AVSampleBufferVideoRenderer
    init() {
        layer.videoGravity = .resizeAspect
        render = layer.sampleBufferRenderer
    }
    private let queue = DispatchQueue(label: "aria.video.display", qos: .userInitiated)
    private var display = H264Display()
    private var timer: DispatchSourceTimer?
    private var first = true
    private var lastRefresh: TimeInterval = 0
    private var lastPicture: TimeInterval = 0

    func start(_ session: VideoSessionProtocol, visible: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard timer == nil else { return }
            let task = DispatchSource.makeTimerSource(queue: queue)
            task.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(3))
            task.setEventHandler { [weak self] in
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                guard let frame = session.receiveFrame() else {
                    if !self.first && now - self.lastPicture > 1.5 {
                        self.first = true
                        self.display.invalidate()
                        self.render.flush(removingDisplayedImage: true)
                        session.requestKeyframe()
                        visible(false)
                    }
                    return
                }
                guard self.render.status != .failed, self.render.isReadyForMoreMediaData,
                      let sample = self.display.sample(frame) else {
                    self.display.invalidate()
                    if self.render.status == .failed { self.render.flush(removingDisplayedImage: true) }
                    if now - self.lastRefresh >= 0.5 {
                        self.lastRefresh = now
                        session.requestKeyframe()
                    }
                    return
                }
                self.render.enqueue(sample)
                self.lastPicture = now
                if self.first { self.first = false; visible(true) }
            }
            timer = task
            task.resume()
            session.requestKeyframe()
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            display = H264Display()
            first = true
            self.render.flush(removingDisplayedImage: true)
        }
    }
}

@MainActor
private final class VideoController: ObservableObject {
    @Published private(set) var available: Bool?
    @Published private(set) var picture = false
    @Published private(set) var camera: CameraSender?
    @Published private(set) var sharing = false
    @Published private(set) var busy = false
    @Published private(set) var canSend = false
    @Published private(set) var encrypted = false
    @Published private(set) var errorText: String?
    fileprivate let receiver = VideoReceiver()
    private var session: VideoSessionProtocol?
    private var receiving = false
    private var front = true
    private var generation = 0

    func run(_ id: String) async {
        // Connected can arrive just before the media handle is installed.
        for _ in 0..<20 {
            if Task.isCancelled { return }
            if let handle = SipEngineManager.shared.videoSession(callId: id) {
                session = handle
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !Task.isCancelled else { return }
        guard let session, session.info().codec == .h264 else { available = false; return }
        available = true
        while !Task.isCancelled {
            let info = session.info()
            guard !info.ended else { close(); available = false; return }
            let allowed = info.canSend && !info.paused
            if (!allowed && (busy || camera != nil)) || (sharing && !info.sending) { stopCamera() }
            if canSend != allowed { canSend = allowed }
            if encrypted != info.encrypted { encrypted = info.encrypted }
            let receive = info.canReceive && !info.paused
            if receive != receiving {
                receiving = receive
                if receive {
                    receiver.start(session) { [weak self] value in
                        Task { @MainActor in
                            guard let self, self.receiving else { return }
                            self.picture = value
                        }
                    }
                } else {
                    receiver.stop()
                    picture = false
                }
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    func preview(switching: Bool = false) {
        guard let session, canSend, !busy, !sharing, UIApplication.shared.applicationState == .active else { return }
        stopCamera()
        front = switching ? !front : true
        let request = generation
        busy = true
        errorText = nil
        Task { [weak self] in
            guard let self else { return }
            let permitted = await AVCaptureDevice.requestAccess(for: .video)
            // The permission alert can return before the app resumes.
            for _ in 0..<10 where permitted && UIApplication.shared.applicationState == .inactive {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard request == generation else { return }
            guard permitted, canSend, UIApplication.shared.applicationState == .active else {
                busy = false
                errorText = String(localized: "Allow camera access in Settings to preview video. Audio continues.")
                return
            }
            let capture = CameraSender(session: session) { [weak self] in
                Task { @MainActor in self?.captureFailed(request) }
            }
            camera = capture
            capture.preview(front: front) { [weak self] ok in
                Task { @MainActor in
                    guard let self, self.generation == request else { return }
                    self.busy = false
                    if !ok { self.captureFailed(request) }
                }
            }
        }
    }

    private func captureFailed(_ request: Int) {
        guard request == generation else { return }
        stopCamera()
        errorText = String(localized: "Camera unavailable. Audio continues.")
    }

    func share() {
        guard let camera, let session, canSend, !busy, !sharing, UIApplication.shared.applicationState == .active else { return }
        sharing = camera.gate.set(true, for: session)
        if !sharing { captureFailed(generation) }
    }

    func stopCamera() {
        generation &+= 1
        camera?.stop()
        camera = nil
        busy = false
        sharing = false
    }

    func close() {
        stopCamera()
        receiving = false
        canSend = false
        session = nil
        picture = false
        receiver.stop()
    }
}

private final class VideoSurface: UIView {
    var content: CALayer? {
        didSet {
            if oldValue !== content && oldValue?.superlayer === layer { oldValue?.removeFromSuperlayer() }
            if let content, content.superlayer !== layer { layer.addSublayer(content) }
            setNeedsLayout()
        }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        if content?.superlayer === layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            content?.frame = bounds
            CATransaction.commit()
        }
    }
}

private struct Picture: UIViewRepresentable {
    let content: CALayer
    func makeUIView(context: Context) -> VideoSurface { VideoSurface() }
    func updateUIView(_ uiView: VideoSurface, context: Context) { uiView.content = content }
}

private struct Preview: UIViewRepresentable {
    let capture: AVCaptureSession
    func makeUIView(context: Context) -> VideoSurface {
        let surface = VideoSurface()
        let layer = AVCaptureVideoPreviewLayer(session: capture)
        layer.videoGravity = .resizeAspect
        surface.backgroundColor = .black
        surface.content = layer
        return surface
    }
    func updateUIView(_ uiView: VideoSurface, context: Context) {}
}

struct CallVideoTile: View {
    let callId: String
    let hangUp: () -> Void
    @Environment(\.scenePhase) private var phase
    @StateObject private var video = VideoController()
    @State private var expanded = false

    var body: some View {
        Group {
            if video.available == true {
                Button { expanded = true } label: {
                    ZStack(alignment: .bottomTrailing) {
                        remote(showPicture: !expanded)
                            .frame(width: 208, height: 117)
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .padding(8).background(.black.opacity(0.65), in: Circle()).padding(6)
                    }
                }
                .accessibilityLabel("Open video")
                .accessibilityIdentifier("call.openVideo")
            } else if video.available == false {
                Label("Audio only", systemImage: "video.slash")
            } else {
                ProgressView().tint(.white)
            }
        }
        .foregroundStyle(.white)
        .task(id: phase) {
            if phase == .active { await video.run(callId) }
        }
        .onChange(of: phase) { _, state in
            if state == .inactive && video.busy && video.camera == nil { return }
            if state != .active {
                expanded = false
                video.close()
            }
        }
        .onChange(of: video.available) { _, value in if value == false { expanded = false } }
        .onDisappear { video.close() }
        .sheet(isPresented: $expanded, onDismiss: { video.stopCamera() }) {
            VStack(spacing: 16) {
                HStack {
                    Label(video.encrypted ? String(localized: "Encrypted video") : String(localized: "Unencrypted video"),
                          systemImage: video.encrypted ? "lock.fill" : "lock.open")
                        .font(.subheadline)
                    Spacer()
                    Button("Done") { video.stopCamera(); expanded = false }
                }
                ZStack(alignment: .bottomTrailing) {
                    remote(showPicture: true)
                    if let camera = video.camera {
                        Preview(capture: camera.capture)
                            .id(ObjectIdentifier(camera))
                            .frame(width: 112, height: 164)
                            .overlay(alignment: .bottom) {
                                Text(video.sharing ? String(localized: "Sharing") : String(localized: "Only you"))
                                    .font(.caption.bold()).padding(6)
                                    .frame(maxWidth: .infinity)
                                    .background(video.sharing ? Color.green.opacity(0.85) : .black.opacity(0.65))
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                            .padding(10)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 22))
                if let error = video.errorText {
                    Text(error).font(.footnote).multilineTextAlignment(.center)
                }
                HStack(spacing: 12) {
                    if video.busy {
                        ProgressView().tint(.white)
                    } else if video.camera == nil && video.canSend {
                        Button { video.preview() } label: { Label("Preview camera", systemImage: "video") }
                            .accessibilityIdentifier("call.cameraPreview")
                    } else if video.camera != nil {
                        if !video.sharing {
                            Button { video.preview(switching: true) } label: { Image(systemName: "camera.rotate") }
                                .accessibilityLabel("Switch camera")
                            Button { video.share() } label: { Label("Share video", systemImage: "video.fill") }
                                .accessibilityIdentifier("call.shareVideo")
                        }
                        Button { video.stopCamera() } label: {
                            if video.sharing { Label("Stop video", systemImage: "video.slash.fill") }
                            else { Image(systemName: "video.slash") }
                        }
                        .accessibilityLabel("Stop video")
                    }
                    Button(role: .destructive) {
                        video.close()
                        expanded = false
                        hangUp()
                    } label: { Image(systemName: "phone.down.fill") }
                        .accessibilityLabel("End call")
                        .tint(.red)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(18)
            .background(Color.black.ignoresSafeArea())
            .preferredColorScheme(.dark)
            .onDisappear { video.stopCamera() }
        }
    }

    private func remote(showPicture: Bool) -> some View {
        ZStack {
            Color(white: 0.10)
            if showPicture { Picture(content: video.receiver.layer) }
            if !video.picture {
                Label("Waiting for video", systemImage: "video.slash")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.8))
            }
        }
    }
}
