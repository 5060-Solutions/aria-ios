import AriaKit
import SwiftUI

/// Do Not Disturb and the three forwards, one switch each.
struct ForwardingView: View {
    let pbx: WatchPBX
    let ownExtension: String
    @State var model: ForwardingModel
    /// The forward whose destination is being chosen.
    @State private var choosing: Choice?

    private struct Choice: Hashable, Identifiable {
        let type: PbxApiClient.ForwardType
        /// Choosing is turning the forward on.
        let enabling: Bool
        var id: String { type.rawValue }
    }

    var body: some View {
        List {
            if let error = model.error {
                Section {
                    Button {
                        Task { await model.refresh() }
                    } label: {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }
            }
            Section {
                Toggle("Do Not Disturb", isOn: Binding(
                    get: { model.dnd ?? false },
                    set: { on in Task { await model.setDnd(on) } }))
                    .disabled(model.dnd == nil || model.busy)
            }
            ForEach(ForwardingRules.order) { type in
                Section {
                    Toggle(Self.title(type), isOn: Binding(
                        get: { model.forward(type)?.enabled ?? false },
                        set: { on in toggle(type, on) }))
                        .disabled(model.dnd == nil || model.busy)
                    if let forward = model.forward(type), !forward.destination.isEmpty {
                        Button {
                            choosing = Choice(type: type, enabling: false)
                        } label: {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(forward.destination)
                                if type == .noAnswer {
                                    Text("After \(forward.ringTimeoutSecs) s")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Forwarding")
        .navigationDestination(item: $choosing) { choice in
            ForwardDestinationView(pbx: pbx, ownExtension: ownExtension) { number in
                choosing = nil
                Task { await model.setDestination(choice.type, number, enabling: choice.enabling) }
            }
        }
        .task { await model.refresh() }
    }

    private func toggle(_ type: PbxApiClient.ForwardType, _ on: Bool) {
        Task {
            if await !model.setEnabled(type, on) { choosing = Choice(type: type, enabling: true) }
        }
    }

    private static func title(_ type: PbxApiClient.ForwardType) -> LocalizedStringKey {
        switch type {
        case .unconditional: return "Always forward"
        case .busy: return "When busy"
        case .noAnswer: return "When not answered"
        }
    }
}
