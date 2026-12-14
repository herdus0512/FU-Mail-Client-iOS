import AuthenticationServices
import FUMailKit
import SwiftUI

/// The Mac's address, this device's token, and Google Sign-In for remote Worker connections.
struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearance") private var appearance: Appearance = .system
    @AppStorage("textSize") private var textSize: TextSize = .standard

    @State private var tailscaleURL = ""
    @State private var token = ""
    @State private var showToken = false
    @State private var checking = false
    @State private var signingIn = false
    @State private var result: String?
    @State private var problem: String?
    @State private var canSaveAnyway = false
    @State private var confirmForget = false

    private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSave: Bool {
        !checking && !signingIn && !trimmed(tailscaleURL).isEmpty
            && (!trimmed(token).isEmpty || app.hasToken)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Appearance & Text") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Appearance")
                            .appFont(.caption)
                            .foregroundStyle(.secondary)
                        SegmentedChoice(options: Appearance.allCases.map { ($0, $0.label) }, selection: $appearance)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Text size")
                            .appFont(.caption)
                            .foregroundStyle(.secondary)
                        SegmentedChoice(options: TextSize.allCases.map { ($0, $0.label) }, selection: $textSize)
                    }
                }

                let authURL = app.authBaseURL(for: tailscaleURL)
                Section("Connection") {
                    AddressRow(label: "Address", placeholder: "https://fumail.example.com", text: $tailscaleURL)

                    if let session = app.workerSession {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Signed in with Google").appFont(.subheadline)
                                if let email = session.email, !email.isEmpty {
                                    Text(email).appFont(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if signingIn {
                                ProgressView()
                            } else {
                                Button("Sign out", role: .destructive) { signOutGoogle() }
                            }
                        }
                    } else {
                        Button {
                            signInWithGoogle()
                        } label: {
                            HStack {
                                Text("Sign in with Google")
                                if signingIn {
                                    Spacer()
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(signingIn || checking || authURL == nil)
                    }

                    HStack {
                        Group {
                            if showToken {
                                TextField(app.hasToken ? "Saved: paste to replace" : "fum_…", text: $token)
                            } else {
                                SecureField(app.hasToken ? "Saved: paste to replace" : "fum_…", text: $token)
                            }
                        }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.password)
                        Button {
                            showToken.toggle()
                        } label: {
                            Image(systemName: showToken ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(showToken ? "Hide token" : "Show token")
                    }

                    Button {
                        save(check: true)
                    } label: {
                        HStack {
                            Text("Save and connect")
                            if checking {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(!canSave)

                    if canSaveAnyway {
                        Button("Save anyway") { save(check: false) }
                    }
                    if let result {
                        Text(result).appFont(.footnote).foregroundStyle(StatusColors.connected)
                    }
                    if let problem {
                        WarningText(problem)
                    }
                    if app.hasToken {
                        Button("Forget token", role: .destructive) { confirmForget = true }
                    }
                }

                Section("About") {
                    LabeledContent("Version", value: AppVersion.text)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("Forget the token?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget token", role: .destructive) {
                    app.forgetToken()
                    result = "Token removed from this device. Revoke it on the Mac too (API → Revoke Device Token)."
                    problem = nil
                }
            } message: {
                Text("FU Mail stops connecting until a new token is pasted.")
            }
            .onAppear {
                if tailscaleURL.isEmpty { tailscaleURL = app.tailscaleURL }
            }
            .onChange(of: tailscaleURL) { canSaveAnyway = false }
            .onChange(of: token) { canSaveAnyway = false }
        }
    }

    private func save(check: Bool) {
        result = nil
        problem = nil
        canSaveAnyway = false
        let typed = trimmed(token).isEmpty ? nil : trimmed(token)
        let settings: ServerSettings
        switch ServerSettings.parse(url: trimmed(tailscaleURL), token: typed ?? app.savedToken() ?? "") {
        case .success(let parsed): settings = parsed
        case .failure(let invalid):
            problem = invalid.message
            return
        }
        Task {
            var connected: String?
            if check {
                checking = true
                defer { checking = false }
                do {
                    let info = try await app.check(settings)
                    connected = "Connected to FU Mail \(info.version)" + (info.device.map { " as “\($0)”" } ?? "") + "."
                } catch {
                    problem = (error as? RemoteProblem)?.message ?? error.localizedDescription
                    canSaveAnyway = true
                    return
                }
            }
            do {
                try app.save(tailscale: settings.display, newToken: typed)
            } catch {
                problem = error.localizedDescription
                return
            }
            token = ""
            showToken = false
            result = connected.map { "\($0) Saved." } ?? "Saved. Connecting to \(settings.display)…"
        }
    }

    private func signInWithGoogle() {
        result = nil
        problem = nil
        signingIn = true
        Task {
            defer { signingIn = false }
            do {
                let session = try await app.signInWithGoogle(serverURL: tailscaleURL)
                result = "Signed in with Google" + (session.email.map { " as \($0)" } ?? "") + "."
            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                return
            } catch {
                problem = (error as? RemoteProblem)?.message ?? error.localizedDescription
            }
        }
    }

    private func signOutGoogle() {
        result = nil
        problem = nil
        signingIn = true
        Task {
            defer { signingIn = false }
            await app.signOutGoogle(serverURL: tailscaleURL)
            result = "Signed out of Google."
        }
    }
}

/// One address with its label, and the plain-HTTP warning when it applies.
private struct AddressRow: View {
    var label: String
    var placeholder: String
    @Binding var text: String

    private var warning: String? {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return (try? ServerSettings.parse(url: text, token: "x").get())?.cleartextWarning
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).appFont(.caption, weight: .semibold).foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if let warning { WarningText(warning) }
        }
        .padding(.vertical, 2)
    }
}
