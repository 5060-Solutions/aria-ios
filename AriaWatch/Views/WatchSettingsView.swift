import SwiftUI

/// The signed-in account and "Sign out". Reached from Home.
struct WatchSettingsView: View {
    let state: WatchState
    let pbx: WatchPBX

    @State private var confirmingSignOut = false
    @State private var signingOut = false

    var body: some View {
        List {
            if let account = state.store.account {
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.displayName)
                            .font(.headline)
                        Text(account.extensionNumber)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                Button("Sign out", role: .destructive) {
                    confirmingSignOut = true
                }
                .disabled(signingOut)
            }
        }
        .confirmationDialog("Sign out of Aria on this watch?", isPresented: $confirmingSignOut,
                            titleVisibility: .visible) {
            Button("Sign out", role: .destructive) {
                signingOut = true
                Task {
                    await pbx.signOut()
                    signingOut = false
                    state.reload()
                }
            }
        }
    }
}
