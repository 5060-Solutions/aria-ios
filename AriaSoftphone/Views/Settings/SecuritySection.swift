import SwiftUI

/// The Settings "Security" group: app lock, Require Encryption, and the
/// recovery row for sealed data whose key is gone. All off by default, like
/// the desktop's.
struct SecuritySection: View {
    let hasAccount: Bool

    @ObservedObject private var lock = AppLockController.shared
    @State private var requireEncryption = EncryptionPolicy.isRequired()
    @State private var lockUnavailable = false
    @State private var showStartFresh = false
    @State private var dataStatus = AtRestVault.shared.status

    var body: some View {
        SectionCard(title: Text("Security"), footer: footer) {
            ToggleRow(title: "App Lock", systemImage: "lock", isOn: Binding(
                get: { lock.isEnabled },
                set: { on in setLock(on) }
            ))
            .accessibilityIdentifier("settings.appLock")

            if lock.isEnabled {
                RowDivider()
                Picker("Auto-Lock", selection: Binding(get: { lock.timeout }, set: { lock.setTimeout($0) })) {
                    ForEach(AppLockTimeout.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .tint(AriaColor.primary)
                .frame(minHeight: ComponentSize.row)
                .accessibilityIdentifier("settings.appLockTimeout")
            }

            if hasAccount {
                RowDivider()
                ToggleRow(title: "Require Encryption", systemImage: "lock.shield", isOn: Binding(
                    get: { requireEncryption },
                    set: { on in
                        requireEncryption = on
                        EncryptionPolicy.setRequired(on)
                    }
                ))
                .accessibilityIdentifier("settings.requireEncryption")
            }

            if dataStatus == .keyLost {
                RowDivider()
                Button {
                    showStartFresh = true
                } label: {
                    NavigationRow(title: "Protected Data Can't Be Read", systemImage: "exclamationmark.triangle")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.startFresh")
            }
        }
        .alert("Start Fresh?", isPresented: $showStartFresh) {
            Button("Cancel", role: .cancel) {}
            Button("Start Fresh", role: .destructive) {
                AtRestRecovery.startFresh()
                dataStatus = AtRestVault.shared.status
            }
        } message: {
            Text("Call history and recordings saved with a key this \(ThisDevice.model) no longer has can't be opened. They are set aside, not deleted, and Aria starts a new history.")
        }
        .alert("App Lock Isn't Available", isPresented: $lockUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Set a passcode in iOS Settings to use App Lock.")
        }
    }

    private var footer: Text {
        var text = Text("App Lock asks for Face ID, Touch ID or your passcode to open Aria. Calls still ring and can be answered while it is locked.")
        if hasAccount {
            text = text + Text(verbatim: " ") + Text("Require Encryption ends any call that can't be encrypted instead of letting it continue unprotected.")
        }
        return text
    }

    private func setLock(_ on: Bool) {
        guard on else {
            // The owner passes the check first; until then the toggle stays on.
            Task { _ = await lock.disable(reason: String(localized: "Turn off App Lock for Aria.")) }
            return
        }
        Task {
            let enabled = await lock.enable(reason: String(localized: "Turn on App Lock for Aria."))
            if !enabled, lock.availability == .unavailable { lockUnavailable = true }
        }
    }
}
