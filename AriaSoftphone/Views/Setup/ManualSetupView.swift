import AriaKit
import SwiftUI

/// Sign in by typing the account in: tenant domain, extension, password,
/// and optionally the SIP server and PBX API address. Validated before
/// anything is stored. With no server typed, the PBX names it
/// (`ManualSetup.resolveCredentials`); sign-in then goes through
/// `AccountSession.login`, as after a QR scan.
struct ManualSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var session = AccountSession.shared

    @State private var form = ManualSetup()
    /// Problems are shown once the user has tried to continue, not while
    /// they are still typing the first field.
    @State private var showProblems = false
    @State private var showAdvanced = false
    /// Asking the PBX for the SIP server.
    @State private var isLookingUp = false
    @State private var lineError: String?
    /// Why the PBX could not name the server; shown until the next try.
    @State private var lookupError: ManualSetup.LookupError?
    @FocusState private var focused: ManualSetup.Field?

    private var problems: [ManualSetup.Field: ManualSetup.Problem] {
        showProblems ? form.problems() : [:]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xl) {
                    if let lookupError {
                        Banner(message: .error(lookupError.message))
                            .accessibilityIdentifier("manualSetup.lookupError")
                    } else if let message = lineError ?? session.errorMessage {
                        Banner(message: .error(message))
                            .accessibilityIdentifier("manualSetup.error")
                    }

                    SectionCard(
                        title: Text("Account"),
                        footer: Text("Your administrator can give you these details. The password is your extension's SIP password.")
                    ) {
                        textField(.domain, "Tenant domain", text: $form.domain, prompt: "acme.ariaroute.com",
                                  content: .URL, keyboard: .URL)
                        textField(.extensionNumber, "Extension", text: $form.extensionNumber, prompt: "1001",
                                  content: .username, keyboard: .asciiCapable)
                        FieldBlock(label: "Password", problem: problems[.password]?.message,
                                   problemIdentifier: "manualSetup.password.problem") {
                            SecureField("Password", text: $form.password)
                                .textContentType(.password)
                                .focused($focused, equals: .password)
                                .submitLabel(.go)
                                .onSubmit(submit)
                                .ariaField(invalid: problems[.password] != nil)
                                .accessibilityIdentifier("manualSetup.password")
                        }
                    }

                    SectionCard(
                        footer: Text("The API address must use HTTPS. Leave these empty unless your administrator gave you different values.")
                    ) {
                        DisclosureGroup(isExpanded: $showAdvanced) {
                            textField(.server, "SIP server", text: $form.server, prompt: String(localized: "Provided by your PBX"),
                                      content: .URL, keyboard: .URL)
                            textField(.apiUrl, "API address", text: $form.apiUrl, prompt: ManualSetup.defaultApiUrl,
                                      content: .URL, keyboard: .URL)
                        } label: {
                            Text("Advanced")
                                .ariaFont(.body)
                                .foregroundStyle(AriaColor.onSurface)
                                .frame(minHeight: ComponentSize.row)
                                // On the label only: on the group it would
                                // replace the fields' own identifiers.
                                .accessibilityIdentifier("manualSetup.advanced")
                        }
                        .tint(AriaColor.primary)
                    }
                }
                .padding(.horizontal, Space.screenMargin)
                .padding(.vertical, Space.m)
            }
            .background(AriaColor.background)
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) {
                AriaButton("Sign In", kind: .prominent, size: .primary, fullWidth: true,
                           isLoading: session.isConnecting || isLookingUp, action: submit)
                    .accessibilityIdentifier("manualSetup.signIn")
                    .padding(.horizontal, Space.screenMargin)
                    .padding(.bottom, Space.xs)
            }
            .navigationTitle("Enter Manually")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func submit() {
        guard !isLookingUp else { return }
        showProblems = true
        lookupError = nil
        lineError = nil
        let found = form.problems()
        guard found.isEmpty else {
            focused = ManualSetup.Field.allCases.first { found[$0] != nil }
            if found[.server] != nil || found[.apiUrl] != nil { showAdvanced = true }
            return
        }
        let form = form
        isLookingUp = true
        Task {
            defer { isLookingUp = false }
            do {
                let credentials = try await form.resolveCredentials { domain, username, password in
                    try await PbxApiClient(baseUrl: form.effectiveApiUrl)
                        .provision(domain: domain, username: username, password: password)
                }
                try await AccountSession.shared.connect(credentials)
                dismiss()
            } catch let error as LineSetupError {
                lineError = error.localizedDescription
                focused = nil
            } catch {
                // Nothing was stored. Never fall back to the tenant domain:
                // it has no DNS records, and the phone would never ring.
                let problem = error as? ManualSetup.LookupError ?? .serverUnknown
                lookupError = problem
                if problem.field == .server { showAdvanced = true }
                focused = problem.field
            }
        }
    }

    private func textField(
        _ field: ManualSetup.Field,
        _ title: LocalizedStringKey,
        text: Binding<String>,
        prompt: String,
        content: UITextContentType,
        keyboard: UIKeyboardType
    ) -> some View {
        let id = Self.identifier(field)
        return FieldBlock(label: title, problem: problems[field]?.message,
                          problemIdentifier: "manualSetup.\(id).problem") {
            TextField(title, text: text, prompt: Text(prompt))
                .textContentType(content)
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused, equals: field)
                .submitLabel(.next)
                .ariaField(invalid: problems[field] != nil)
                .accessibilityIdentifier("manualSetup.\(id)")
        }
    }

    static func identifier(_ field: ManualSetup.Field) -> String {
        switch field {
        case .domain: return "domain"
        case .server: return "server"
        case .extensionNumber: return "extension"
        case .password: return "password"
        case .apiUrl: return "apiUrl"
        }
    }
}
