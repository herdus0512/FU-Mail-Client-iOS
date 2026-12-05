import FUMailKit
import SwiftUI

/// A Home Screen quick action's card (Rest of today, Pending drafts), over the conversations, asked for at
/// once without making a chat. Tapping a draft opens it in a new chat, with its Edit.
struct QuickLookView: View {
    var kind: QuickLook
    var client: RemoteClient
    var onOpenChat: (Conversation.ID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var answer: QuickLook.Answer?
    @State private var summary: String?
    @State private var summaryLabel = ""
    @State private var summaryStatus: String?
    @State private var summaryNote: String?
    @State private var summarizing = false
    @State private var speaker = Speaker()

    var body: some View {
        NavigationStack {
            ScrollView {
                Group {
                    switch answer {
                    case nil:
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                    case .problem(let text):
                        WarningText(text).frame(maxWidth: .infinity, alignment: .leading)
                    case .card(.events(let events)):
                        EventListCardView(card: events)
                    case .card(.draftList(let drafts)):
                        DraftListCardView(card: drafts,
                                          scope: CardScope(client: client, conversationID: UUID(), messageID: UUID(),
                                                           busy: false, connected: true)) { draft in
                            Task {
                                guard let id = await client.openDraftInNewChat(draft) else { return }
                                dismiss()
                                onOpenChat(id)
                            }
                        }
                    case .card:
                        EmptyView()
                    }
                    if case .card = answer { summarizeSection }
                }
                .padding(14)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(kind.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) {
                    Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("Ask again")
                }
            }
            .task { await load() }
            .onDisappear { speaker.stop() }
        }
    }

    /// Writes an on-device summary (offline Gemma, else Apple Intelligence) into the card without speaking.
    /// When a non-empty summary is present, a separate speaker button beside the source label reads it aloud.
    private var summarizeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                guard let answer else { return }
                speaker.stop()
                summarizing = true
                summary = nil
                summaryLabel = ""
                summaryNote = nil
                Task {
                    let result = await OnDeviceSummary.summarize(kind, answer: answer) { status in
                        summaryStatus = status
                    }
                    summaryStatus = nil
                    switch result {
                    case .success(let result):
                        summary = result.text
                        summaryLabel = result.sourceLabel
                    case .failure(let problem):
                        summaryNote = problem.message
                    }
                    summarizing = false
                }
            } label: {
                HStack(spacing: 6) {
                    if summarizing { ProgressView().controlSize(.small) }
                    Text("Summarise")
                }
            }
            .buttonStyle(.bordered)
            .disabled(summarizing)
            if let summaryNote { WarningText(summaryNote) }
            if let summaryStatus {
                Text(summaryStatus).appFont(.caption).foregroundStyle(.secondary)
            }
            if let statusNote = speaker.statusNote {
                Text(statusNote).appFont(.caption).foregroundStyle(.secondary)
            }
            if let summary {
                Text(summary).appFont(.subheadline)
                if !summaryLabel.isEmpty || QuickLook.canReadAloud(summary) {
                    HStack(spacing: 8) {
                        if !summaryLabel.isEmpty {
                            Text(summaryLabel).appFont(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if QuickLook.canReadAloud(summary) {
                            readAloudButton(for: summary)
                        }
                    }
                }
            }
        }
        .padding(.top, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func readAloudButton(for text: String) -> some View {
        if speaker.isSynthesizing {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Preparing speech")
        } else if speaker.isSpeaking {
            Button {
                speaker.stop()
            } label: {
                Image(systemName: "stop.fill")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Stop reading")
        } else {
            Button {
                speaker.speak(text)
            } label: {
                Image(systemName: "speaker.wave.2")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Read aloud")
        }
    }

    private func load() async {
        speaker.stop()
        answer = nil
        summary = nil
        summaryLabel = ""
        summaryNote = nil
        answer = await client.quickLook(kind)
    }
}

/// The quick action iOS opened the app with, for HomeView to show.
@MainActor
@Observable
final class QuickActions {
    static let shared = QuickActions()
    var pending: QuickLook?

    func take(_ item: UIApplicationShortcutItem?) {
        if let item, let kind = QuickLook(rawValue: item.type) { pending = kind }
    }
}

/// Hands iOS's quick actions to `QuickActions`: at launch, and while running.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        QuickActions.shared.take(options.shortcutItem)
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = QuickActionSceneDelegate.self
        return configuration
    }
}

final class QuickActionSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        QuickActions.shared.take(shortcutItem)
        completionHandler(QuickLook(rawValue: shortcutItem.type) != nil)
    }
}
