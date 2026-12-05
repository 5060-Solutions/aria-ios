import AriaKit
import SwiftUI

/// Where a forward goes: a recent number, or one typed on the keypad.
struct ForwardDestinationView: View {
    let pbx: WatchPBX
    let ownExtension: String
    /// Called with the chosen number; the caller saves it.
    let onChoose: (String) -> Void

    @State private var suggestions: [String] = []

    var body: some View {
        List {
            if !suggestions.isEmpty {
                Section("Recents") {
                    ForEach(suggestions, id: \.self) { number in
                        Button(number) { onChoose(number) }
                    }
                }
            }
            Section {
                NavigationLink("Enter a number") {
                    // An emergency number is refused by the model, which says so.
                    KeypadView(confirmTitle: "Save", confirmImage: "checkmark", onCall: onChoose)
                }
            }
        }
        .navigationTitle("Forward to")
        .task {
            // Recents are a convenience: without them the keypad still works.
            if let calls = try? await pbx.recentCalls(limit: RecentsModel.limit) {
                suggestions = ForwardingRules.suggestions(from: Recents.from(calls, ownExtension: ownExtension))
            }
        }
    }
}
