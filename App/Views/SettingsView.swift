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
    @State private var useCloudTts = KokoroVoiceStore.useCloudTts
    @State private var geminiApiKey = KokoroVoiceStore.geminiApiKey
    @State private var isRefreshingVoice = false
    @State private var voiceStatus: String?
    @State private var pocketComputeStatus = "Checking…"
    @State private var result: String?
    @State private var problem: String?
    @State private var canSaveAnyway = false
    @State private var confirmForget = false
    @State private var useLocalLLM = GemmaModelStore.useLocalLLM
    @State private var confirmDeleteGemma = false
    /// A download or update asked for on cellular (or another metered network): `force`, waiting for confirmation.
    @State private var cellularDownloadForce: Bool?
    /// A voice bundle refresh or update asked for on cellular (or another metered network), waiting for confirmation.
    @State private var confirmCellularVoiceRefresh = false
    @State private var voiceTestSpeaker = Speaker()
    @State private var voiceStats = PocketSpeechStats.lastReport
    @State private var voiceLoadProblems = PocketSpeechStats.loadProblems
    private var gemma = GemmaModelController.shared

    private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSave: Bool {
        !checking && !signingIn && !trimmed(tailscaleURL).isEmpty
            && (!trimmed(token).isEmpty || app.hasToken)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    AddressRow(label: "Address", placeholder: "https://fumail.example.com", text: $tailscaleURL)
                } header: {
                    Text("Mac")
                } footer: {
                    Text("Remote Worker (https://<hostname>) with Sign in with Google below, or over Tailscale: "
                         + "http://<mac>:8765, http://100.x.y.z:8765, or https://<mac>.<tailnet>.ts.net.")
                }

                let authURL = app.authBaseURL(for: tailscaleURL)
                Section {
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
                } header: {
                    Text("Google Sign-In")
                } footer: {
                    if let authURL {
                        Text("Signs in via \(authURL.absoluteString) and sends X-Edge-Token only on https:// "
                             + "requests alongside your device token.")
                    } else {
                        Text("Enter an https:// address above to sign in with Google.")
                    }
                }

                Section {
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
                } header: {
                    Text("Device token")
                } footer: {
                    Text("Make one on the Mac: API → New Device Token…, named for this device. It's shown once. "
                         + "It's kept in this device's Keychain, never synced or backed up.")
                }

                Section {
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
                }

                Section {
                    SegmentedChoice(options: Appearance.allCases.map { ($0, $0.label) }, selection: $appearance)
                } header: {
                    Text("Appearance")
                }

                Section {
                    SegmentedChoice(options: TextSize.allCases.map { ($0, $0.label) }, selection: $textSize)
                } header: {
                    Text("Text size")
                } footer: {
                    Text("Every text 12% smaller or 15% larger than the size set for iOS (Settings → Display & Brightness → "
                         + "Text Size), as in the Android app.")
                }

                Section {
                    Toggle("Cloud TTS when online (en-AU)", isOn: $useCloudTts)
                        .onChange(of: useCloudTts) { _, newValue in
                            KokoroVoiceStore.useCloudTts = newValue
                        }
                    SecureField("Gemini API key", text: $geminiApiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: geminiApiKey) { _, newValue in
                            KokoroVoiceStore.geminiApiKey = newValue
                        }
                    Button {
                        Task {
                            if await GemmaModelStore.isOnExpensiveNetwork() {
                                confirmCellularVoiceRefresh = true
                            } else {
                                refreshVoice()
                            }
                        }
                    } label: {
                        HStack {
                            Text(PocketVoiceStore.isUpdateAvailable
                                 ? "Update Offline Voice to v\(PocketVoiceStore.bundleVersion) (\(PocketVoiceStore.approximateDownloadSize))"
                                 : "Refresh Voice Bundle")
                            Spacer()
                            if isRefreshingVoice {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(isRefreshingVoice)
                    if let voiceStatus {
                        Text(voiceStatus)
                            .appFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("Offline Voice") {
                        Text(pocketComputeStatus)
                            .appFont(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                    .task {
                        pocketComputeStatus = await PocketSpeechEngine.computePlanSummary()
                    }
                    if PocketVoiceStore.isInstalled {
                        Button(voiceTestSpeaker.isSpeaking ? "Stop Test" : "Test Offline Voice") {
                            if voiceTestSpeaker.isSpeaking {
                                voiceTestSpeaker.stop()
                            } else {
                                voiceTestSpeaker.speak(Self.voiceTestText, offlineOnly: true)
                            }
                        }
                        .disabled(isRefreshingVoice)
                        if let note = voiceTestSpeaker.statusNote {
                            Text(note)
                                .appFont(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let voiceStats {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Last offline voice run")
                            Text(voiceStats)
                                .appFont(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    if let voiceLoadProblems {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Offline voice load problems")
                            Text(voiceLoadProblems)
                                .appFont(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                } header: {
                    Text("Voice (TTS)")
                } footer: {
                    Text("Uses Gemini 3.8 Flash-Lite TTS (Puck, en-AU) when online and falls back to offline Pocket TTS (en-AU). "
                         + "Shared with FU Memo via App Group.")
                }

                offlineSummarySection

                if app.hasToken {
                    Section {
                        Button("Forget token", role: .destructive) { confirmForget = true }
                    } footer: {
                        Text("Removes the token from this device. Revoke it on the Mac too (API → Revoke Device Token).")
                    }
                }

                Section {
                } footer: {
                    Text("FU Mail for iOS \(AppVersion.text)")
                        .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("Delete the offline model?", isPresented: $confirmDeleteGemma, titleVisibility: .visible) {
                Button("Delete Offline Model", role: .destructive) { gemma.delete() }
            } message: {
                Text("Frees about \(GemmaModelStore.installedSizeText). FU Memo uses the same copy, so it's removed there too.")
            }
            .confirmationDialog(
                "Download \(GemmaModelStore.approximateDownloadSize) on cellular?",
                isPresented: Binding(
                    get: { cellularDownloadForce != nil },
                    set: { if !$0 { cellularDownloadForce = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Download Now") {
                    if let force = cellularDownloadForce { gemma.download(force: force) }
                    cellularDownloadForce = nil
                }
            } message: {
                Text("This network looks like cellular or a hotspot. The offline model is large; Wi-Fi is better.")
            }
            .confirmationDialog(
                "Download \(PocketVoiceStore.approximateDownloadSize) on cellular?",
                isPresented: $confirmCellularVoiceRefresh,
                titleVisibility: .visible
            ) {
                Button("Download Now") { refreshVoice() }
            } message: {
                Text("This network looks like cellular or a hotspot. Wi-Fi is better for the voice bundle.")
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
            .onReceive(NotificationCenter.default.publisher(for: PocketSpeechStats.didChange)) { _ in
                voiceStats = PocketSpeechStats.lastReport
                voiceLoadProblems = PocketSpeechStats.loadProblems
            }
            .onDisappear { voiceTestSpeaker.stop() }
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

extension SettingsView {
    /// The offline LFM3 1.7B summary model, as FU Memo's Settings: toggle, download with progress, version, compute
    /// plan, a test run and the last run's and warm-up's timings. The model is shared with FU Memo; the switch and "prepared" are this app's own.
    @ViewBuilder
    var offlineSummarySection: some View {
        Section {
            Toggle("Offline LFM3 summary", isOn: $useLocalLLM)
                .onChange(of: useLocalLLM) { _, newValue in
                    GemmaModelStore.useLocalLLM = newValue
                }
            LabeledContent("Offline LFM3") {
                Text(gemma.detail)
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            switch gemma.phase {
            case .downloading(let fraction):
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: fraction)
                    Text("Downloading \(Int(fraction * 100))% of \(GemmaModelStore.approximateDownloadSize). "
                         + "Keep FU Mail open until it's done.")
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                }
            case .preparing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Preparing offline model… This takes about 2 minutes, once. Keep FU Mail open and the "
                         + "screen on until it's done.")
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                }
            case .testing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(GemmaModelStore.isPrepared ? "Summarising a sample day…"
                         : "Loading and summarising a sample day… (about 2 minutes the first time)")
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                }
            case .failed(let message):
                Text(message)
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
            case .idle:
                EmptyView()
            }
            if gemma.isInstalled {
                if gemma.isUpdateAvailable {
                    Button("Update to v\(GemmaModelStore.bundleVersion) (\(GemmaModelStore.approximateDownloadSize))") {
                        startDownload(force: true)
                    }
                    .disabled(gemma.isBusy)
                }
                if !GemmaModelStore.isPrepared {
                    Button("Prepare Now") { gemma.prepareNow() }
                        .disabled(gemma.isBusy)
                }
                Button("Test Offline Model") { gemma.runTest() }
                    .disabled(gemma.isBusy)
                offlineStats
                if !gemma.isUpdateAvailable {
                    Button("Refresh Offline Model") { startDownload(force: true) }
                        .disabled(gemma.isBusy)
                }
                Button("Delete Offline Model", role: .destructive) { confirmDeleteGemma = true }
                    .disabled(gemma.isBusy)
            } else {
                Button("Download Offline Model (\(GemmaModelStore.approximateDownloadSize))") {
                    startDownload(force: false)
                }
                .disabled(gemma.isBusy)
            }
        } header: {
            Text("Offline Summary")
        } footer: {
            Text("LFM3 1.7B runs on the Neural Engine and writes Summarise summaries offline, before Apple "
                 + "Intelligence. It downloads only when you tap Download and is shared with FU Memo; the switch is per "
                 + "app. Licensed under LFM Open License v1.0.")
        }
        .onAppear { gemma.refresh() }
    }

    /// The last run's and warm-up's timings, and the test's summary, to compare a first load with later ones.
    @ViewBuilder
    private var offlineStats: some View {
        if let run = gemma.lastRun {
            VStack(alignment: .leading, spacing: 2) {
                Text(run.heading)
                Text(run.line)
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        if let warmUp = gemma.lastWarmUp {
            VStack(alignment: .leading, spacing: 2) {
                Text("Last warm-up")
                Text(warmUp)
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        if let output = gemma.testOutput {
            Text(output)
                .appFont(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    private static let voiceTestText = "This is a test of the offline voice. It reads each part aloud as soon as it "
        + "is ready, so you should hear it start within a second or so. The stats below show how long each part took."

    /// Re-downloads the Pocket TTS voice bundle (the update, when one is offered).
    private func refreshVoice() {
        voiceTestSpeaker.stop()
        isRefreshingVoice = true
        voiceStatus = nil
        Task {
            do {
                _ = try await PocketVoiceStore.refresh()
                voiceStatus = "Pocket TTS (en-AU) voice bundle updated."
                pocketComputeStatus = await PocketSpeechEngine.computePlanSummary()
            } catch {
                voiceStatus = "Update failed: \(error.localizedDescription)"
            }
            isRefreshingVoice = false
        }
    }

    /// Downloads right away on Wi-Fi; on cellular or a hotspot, asks first.
    private func startDownload(force: Bool) {
        Task {
            if await GemmaModelStore.isOnExpensiveNetwork() {
                cellularDownloadForce = force
            } else {
                gemma.download(force: force)
            }
        }
    }
}
