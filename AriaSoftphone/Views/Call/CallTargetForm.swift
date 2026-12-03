import SwiftUI

/// The shared body of the Transfer and Add Call sheets: a number field in
/// the display style, Choose from Contacts, an explanation, an error, and
/// the sheet's actions underneath.
struct CallTargetForm<Actions: View>: View {
    @Binding var number: String
    let explanation: Text
    var errorMessage: String?
    var isDisabled = false
    @ViewBuilder var actions: () -> Actions

    @State private var showContactPicker = false
    @Environment(\.onLockedSurface) private var onLockedSurface

    /// The address book is not offered from the call screen above the app
    /// lock: it would show who the owner knows to whoever holds a locked phone.
    static func offersContacts(onLockedSurface: Bool) -> Bool { !onLockedSurface }
    @FocusState private var fieldFocused: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: Space.l) {
                TextField("Number or extension", text: $number)
                    .ariaFont(.title)
                    .multilineTextAlignment(.center)
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                    .focused($fieldFocused)
                    .disabled(isDisabled)
                    .ariaField()
                    .accessibilityLabel(Text("Number or extension"))

                if Self.offersContacts(onLockedSurface: onLockedSurface) {
                    AriaButton("Choose from Contacts", systemImage: "person.crop.circle", kind: .standard,
                               fullWidth: true) {
                        showContactPicker = true
                    }
                    .disabled(isDisabled)
                }

                explanation
                    .ariaFont(.bodySmall)
                    .foregroundStyle(AriaColor.onSurfaceVariant)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)

                if let errorMessage {
                    Banner(message: .error(errorMessage))
                }

                VStack(spacing: Space.s) {
                    actions()
                }
                .padding(.top, Space.xs)
            }
            .padding(.horizontal, Space.screenMargin)
            .padding(.top, Space.l)
            .padding(.bottom, Space.xl)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(AriaColor.background)
        .sheet(isPresented: $showContactPicker) {
            ContactPhonePicker { picked in
                // Contacts store numbers formatted for reading.
                number = picked.filter { !" ()-.\u{00A0}".contains($0) }
            }
            .ignoresSafeArea()
        }
        .onAppear { fieldFocused = true }
    }
}
