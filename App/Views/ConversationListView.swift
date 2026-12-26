import FUMailKit
import FUUI
import SwiftUI

/// The conversations, newest first, with history search across them. Swipe to delete; touch and
/// hold to rename.
struct ConversationListView: View {
    @Environment(AppModel.self) private var app
    @Binding var selection: Conversation.ID?
    /// Set with a history search result: the message that matched.
    @Binding var jumpTo: MessageJump?
    /// The list and the chat side by side (iPad): the indicator sits over the chat then.
    var sideBySide: Bool
    var onSettings: () -> Void

    @State private var query = ""
    @State private var hits: [SearchHit]?
    @State private var searchProblem: String?
    @State private var renaming: Conversation?
    @State private var newTitle = ""
    @State private var deleting: Conversation?

    /// The iPad's narrow sidebar keeps its cards; the iPhone's lists run the full width, as on Android.
    private static let isPad = UIDevice.current.userInterfaceIdiom == .pad

    var body: some View {
        VStack(spacing: 0) {
            Banners(client: app.client)
            if let client = app.client {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    conversations(client)
                } else {
                    searchResults
                }
            } else {
                NotSetUp(onSettings: onSettings)
            }
        }
        .background(Self.isPad ? Color(.systemGroupedBackground) : Color(.systemBackground))
        // No title: the toolbar's buttons are the top of the page.
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Side by side (iPad), the indicator sits over the chat, leaving the narrow column room.
            if !sideBySide {
                ToolbarItem(placement: .topBarLeading) {
                    ConnectionIndicator(client: app.client, onSettings: onSettings)
                }
            }
            if let client = app.client {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { if let id = await client.startConversation() { selection = id } }
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("New conversation")
                    .keyboardShortcut("n", modifiers: .command)
                }
                // Each button in its own capsule, apart from the next.
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: onSettings) { Label("Settings", systemImage: "gear") }
                    .accessibilityLabel("Settings")
            }
        }
        .searchable(text: $query, prompt: "Search history")
        .task(id: query) { await search() }
        #if DEBUG
        // `make run-fake SEARCH=bob`: searches the history and opens the first result as a tap does,
        // for checking it without typing into the Simulator. Debug only.
        .task {
            guard let words = ProcessInfo.processInfo.environment["FUMAIL_SEARCH"] else { return }
            try? await Task.sleep(for: .seconds(2))
            query = words
            for _ in 0..<20 where hits?.first == nil { try? await Task.sleep(for: .milliseconds(250)) }
            if let hit = hits?.first { open(hit) }
        }
        #endif
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Title", text: $newTitle)
            Button("Rename") {
                if let renaming { app.client?.rename(renaming.id, to: newTitle) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete “\(deleting?.title ?? "")”?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                guard let deleting, let client = app.client else { return }
                if selection == deleting.id { selection = nil }
                client.delete(deleting.id)
            }
        } message: {
            Text("It's deleted from the Mac's history too.")
        }
    }

    @ViewBuilder
    private func conversations(_ client: RemoteClient) -> some View {
        let conversations = client.state.conversations
        if conversations.isEmpty {
            ContentUnavailableView {
                Label(client.state.connection.connected ? "No conversations" : "Connecting…",
                      systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text(client.state.connection.connected ? "Start one with the pencil." : client.display)
            }
        } else {
            List(selection: $selection) {
                ForEach(conversations) { conversation in
                    ConversationRow(conversation: conversation, answering: client.state.isAnswering(conversation.id),
                                    dot: !Self.isPad)
                        .tag(conversation.id)
                        .modifier(RowInsets(on: !Self.isPad))
                        .swipeActions {
                            Button("Delete", systemImage: "trash", role: .destructive) { deleting = conversation }
                        }
                        .contextMenu {
                            Button("Rename…", systemImage: "pencil") {
                                newTitle = conversation.title
                                renaming = conversation
                            }
                            Button("Delete…", systemImage: "trash", role: .destructive) { deleting = conversation }
                        }
                }
            }
            .modifier(ListLook(inset: Self.isPad))
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        if let searchProblem {
            WarningText(searchProblem).padding()
            Spacer()
        } else if let hits {
            if hits.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                // Tied to the selection like the chat list: on the iPhone the split view opens the
                // chat only for a selection made in a list (plain buttons setting it did nothing).
                List(hits, selection: Binding(get: { selection }, set: { id in
                    if let hit = hits.first(where: { $0.id == id }) { open(hit) } else { selection = id }
                })) { hit in
                    SearchHitRow(hit: hit)
                }
                .modifier(ListLook(inset: Self.isPad))
            }
        } else {
            ProgressView().padding()
            Spacer()
        }
    }

    /// A history search result: its chat, scrolled to the message that matched.
    private func open(_ hit: SearchHit) {
        jumpTo = hit.messageID.map { MessageJump(conversationID: hit.conversationID, messageID: $0) }
        selection = hit.conversationID
    }

    /// History search: after a short pause in typing, not per keystroke.
    private func search() async {
        let words = query.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty, let client = app.client else {
            hits = nil
            searchProblem = nil
            return
        }
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        do {
            hits = try await client.searchHistory(words)
            searchProblem = nil
        } catch is CancellationError {
        } catch {
            searchProblem = (error as? RemoteProblem)?.message ?? error.localizedDescription
        }
    }
}

/// Cards in a grouped list (the iPad's sidebar), or rows from edge to edge (the iPhone), which leave
/// the titles the most room, above all in landscape.
private struct ListLook: ViewModifier {
    var inset: Bool

    func body(content: Content) -> some View {
        if inset {
            content.listStyle(.insetGrouped)
        } else {
            content.listStyle(.plain)
        }
    }
}

private struct ConversationRow: View {
    var conversation: Conversation
    var answering: Bool
    /// The iPhone's look, as FU SNS's chat list: a dot on the left while the Mac answers, then the
    /// title and the date. The iPad's sidebar keeps the spinner.
    var dot: Bool

    var body: some View {
        // One line, as the Android app: the title, then the date on the right.
        HStack(spacing: FUSpacing.sm) {
            if dot {
                Circle().fill(answering ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear))
                    .frame(width: 9, height: 9)
                    .accessibilityLabel("Answering")
                    .accessibilityHidden(!answering)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // 16 pt and regular, as Android's titles: more of a title fits than in bold.
                Text(conversation.title).appFont(.callout).lineLimit(1)
                Spacer(minLength: dot ? 4 : 8)
                if answering, !dot { ProgressView().controlSize(.small) }
                Text(CardDates.short(conversation.updatedAt))
                    .appFont(dot ? .subheadline : .caption)
                    .foregroundStyle(.secondary)
            }
            // The divider starts under the title, past the dot.
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
    }
}

/// FU SNS's row insets on the iPhone: little on the left, where the dot leaves room, more on the right.
private struct RowInsets: ViewModifier {
    var on: Bool

    func body(content: Content) -> some View {
        if on {
            content.listRowInsets(EdgeInsets(top: FUSpacing.sm, leading: FUSpacing.xs,
                                             bottom: FUSpacing.sm, trailing: FUSpacing.lg))
        } else {
            content
        }
    }
}

private struct SearchHitRow: View {
    var hit: SearchHit

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(hit.title).lineLimit(1)
                Spacer()
                if hit.byMeaning == true {
                    Text("by meaning").appFont(.caption2).foregroundStyle(.secondary)
                }
            }
            Text(Self.highlighted(hit.snippet))
                .appFont(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
            Text(hit.updatedAt, format: .relative(presentation: .named))
                .appFont(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    /// The matched words, which the Mac puts between « and », in bold.
    static func highlighted(_ snippet: String) -> AttributedString {
        var result = AttributedString()
        var bold = false
        var part = ""
        func flush() {
            var piece = AttributedString(part)
            if bold { piece.font = .caption.bold() }
            result += piece
            part = ""
        }
        for character in snippet {
            if character == "«" || character == "»" {
                flush()
                bold = character == "«"
            } else {
                part.append(character)
            }
        }
        flush()
        return result
    }
}

struct NotSetUp: View {
    var onSettings: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Not set up", systemImage: "desktopcomputer")
        } description: {
            Text("FU Mail shows the conversations of FU Mail on your Mac. Add the Mac's address and a device token to connect.")
        } actions: {
            Button("Settings", action: onSettings).buttonStyle(.borderedProminent)
        }
    }
}
