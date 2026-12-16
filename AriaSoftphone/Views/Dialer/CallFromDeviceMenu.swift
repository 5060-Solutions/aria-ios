import SwiftUI

/// Next to Call on the dial pad: "Call from <device>" for each of the user's
/// other devices the PBX says can place a call. Absent when there is none,
/// nothing is dialed or the number is an emergency number.
struct CallFromDeviceMenu: View {
    @ObservedObject private var model = OriginateModel.shared
    let number: String
    let size: CGFloat
    var video: (() -> Void)? = nil
    let onPlaced: () -> Void

    var body: some View {
        if model.offersMenu(for: number) {
            Menu {
                if let video, CallVideo.mayDial(number) {
                    Button("Video call", systemImage: "video.fill", action: video)
                    Divider()
                }
                ForEach(model.devices) { device in
                    Button {
                        Task {
                            await model.call(number, from: device)
                            if model.isBusy { onPlaced() }
                        }
                    } label: {
                        Label(String(localized: "Call from \(device.displayName)"), systemImage: "iphone.and.arrow.forward")
                    }
                }
            } label: {
                Image(systemName: "iphone.and.arrow.forward")
                    .font(.title2)
                    .foregroundStyle(AriaColor.primary)
                    .frame(width: size, height: size)
                    .contentShape(.circle)
            }
            .disabled(model.isBusy)
            .accessibilityLabel(Text("Call from another device"))
            .accessibilityIdentifier("dialer.callFromDevice")
        } else if let video, CallVideo.mayDial(number) {
            Button(action: video) {
                Image(systemName: "video.fill")
                    .font(.title2)
                    .foregroundStyle(AriaColor.primary)
                    .frame(width: size, height: size)
                    .contentShape(.circle)
            }
            .accessibilityLabel(Text("Video call"))
            .accessibilityIdentifier("dialer.video")
        } else {
            Color.clear.frame(width: size, height: size).accessibilityHidden(true)
        }
    }
}

/// Progress of a call placed from another device, over the dial pad.
struct OriginateProgressBanner: View {
    @ObservedObject private var model = OriginateModel.shared

    var body: some View {
        if let text = model.message {
            Banner(message: kind(text), onDismiss: model.progress.isInFlight ? nil : { model.dismiss() })
                .accessibilityIdentifier("dialer.originateProgress")
                .padding(.horizontal, Space.screenMargin)
                .task(id: text) {
                    UIAccessibility.post(notification: .announcement, argument: text)
                    if case .connected = model.progress {
                        try? await Task.sleep(for: .seconds(5))
                        model.dismiss()
                    }
                }
        }
    }

    private func kind(_ text: String) -> BannerMessage {
        switch model.progress {
        case .failed: return .error(text)
        case .connected: return .success(text)
        default: return .info(text)
        }
    }
}
