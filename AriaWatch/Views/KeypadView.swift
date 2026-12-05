import AriaKit
import SwiftUI

/// 4x3 keypad. Call is wired by the calling screens; without a handler the
/// button stays disabled.
struct KeypadView: View {
    /// What the green button says and does; "Call" unless the screen is
    /// choosing a number for something else.
    var confirmTitle: LocalizedStringKey = "Call"
    var confirmImage = "phone.fill"
    var onCall: ((String) -> Void)?
    var onQuickCall: ((String) -> Void)?

    @State private var digits = ""

    private static let rows: [[Character]] = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"], ["*", "0", "#"]]

    var body: some View {
        VStack(spacing: 2) {
            HStack {
                Text(digits.isEmpty ? " " : digits)
                    .font(.title3.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .frame(maxWidth: .infinity)
                Button {
                    digits = Keypad.backspace(digits)
                } label: {
                    Image(systemName: "delete.left")
                }
                .buttonStyle(.plain)
                .disabled(digits.isEmpty)
                .accessibilityLabel("Delete")
            }
            ForEach(Self.rows, id: \.self) { row in
                HStack(spacing: 2) {
                    ForEach(row, id: \.self) { key in
                        keyButton(key)
                    }
                }
            }
            CallButton(title: confirmTitle, systemImage: confirmImage, enabled: !digits.isEmpty && onCall != nil,
                       onTap: { onCall?(digits) }, onLongPress: onQuickCall.map { quick in { quick(digits) } })
        }
        .navigationTitle("Keypad")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func keyButton(_ key: Character) -> some View {
        let label = Text(String(key)).font(.title3).frame(maxWidth: .infinity, minHeight: 30)
        if key == "0" {
            // Tap types 0, long-press types +.
            label
                .background(.gray.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                .onTapGesture { digits = Keypad.append(digits, "0") }
                .onLongPressGesture { digits = Keypad.append(digits, "+") }
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { digits = Keypad.append(digits, "0") }
                .accessibilityAction(named: Text("Add plus")) { digits = Keypad.append(digits, "+") }
        } else {
            Button { digits = Keypad.append(digits, key) } label: { label }
                .buttonStyle(.plain)
                .background(.gray.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
