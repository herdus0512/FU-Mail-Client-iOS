import Foundation
import Testing
@testable import FUMailKit

struct DeepLinkTests {
    @Test func parsesTriageAndOpenChatURLs() {
        let chatID = UUID()
        #expect(DeepLink(url: URL(string: "fumail://triage")!) == .triage)
        #expect(DeepLink(url: URL(string: "FUMAIL://TRIAGE")!) == .triage)
        #expect(DeepLink(url: URL(string: "fumail://open?chat=\(chatID.uuidString)")!) == .chat(chatID))
        #expect(DeepLink(url: URL(string: "fumail://open?other=1&chat=\(chatID.uuidString.lowercased())")!) == .chat(chatID))
    }

    @Test func rejectsUnknownOrIncompleteURLs() {
        #expect(DeepLink(url: URL(string: "https://example.com/triage")!) == nil)
        #expect(DeepLink(url: URL(string: "fumail://unknown")!) == nil)
        #expect(DeepLink(url: URL(string: "fumail://open")!) == nil)
        #expect(DeepLink(url: URL(string: "fumail://open?chat=not-a-uuid")!) == nil)
    }

    @Test func resolvesAgainstConversations() {
        let now = Date()
        let first = ConversationListItem(id: UUID(), title: "Inbox", createdAt: now, updatedAt: now)
        let triage = ConversationListItem(id: UUID(), title: " triage ", createdAt: now, updatedAt: now)
        let other = ConversationListItem(id: UUID(), title: "Notes", createdAt: now, updatedAt: now)

        #expect(DeepLink.triage.resolve(in: [first, triage, other]) == triage.id)
        #expect(DeepLink.triage.resolve(in: [first, other]) == nil)
        #expect(DeepLink.chat(other.id).resolve(in: [first, triage, other]) == other.id)
        #expect(DeepLink.chat(UUID()).resolve(in: [first, triage, other]) == nil)
    }
}
