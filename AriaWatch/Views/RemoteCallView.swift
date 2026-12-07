import AriaKit
import SwiftUI

/// A call placed on another device: how it is going, from the request to the
/// device ringing to the call starting there.
struct RemoteCallView: View {
    @State var model: RemoteCallModel
    let destination: String
    let device: UserDevice
    let onChooseAnother: () -> Void
    let onDone: () -> Void

    /// How long "Talking on your …" stays before the screen closes.
    static let closeAfter: Duration = .seconds(3)

    @State private var started = false

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                switch model.phase {
                case .idle:
                    ProgressView()
                case .contacting(let name):
                    ProgressView()
                    Text("Calling your \(name)…")
                case .ringing(let name):
                    Image(systemName: "phone.arrow.up.right")
                        .font(.title2)
                        .accessibilityHidden(true)
                    if device.isPhone {
                        Text("Answer on your \(name) to start the call")
                    } else {
                        Text("Your \(name) is calling")
                    }
                case .connected(let name):
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text("Talking on your \(name)")
                case .failed(let error):
                    Text(error.watchMessage)
                    Button("Choose another device", action: onChooseAnother)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
        }
        .task {
            guard !started else { return }
            started = true
            await model.start(destination: destination, device: device)
        }
        .task(id: model.phase) {
            guard case .connected = model.phase else { return }
            try? await Task.sleep(for: Self.closeAfter)
            if !Task.isCancelled { onDone() }
        }
        .onDisappear { model.cancel() }
    }
}
