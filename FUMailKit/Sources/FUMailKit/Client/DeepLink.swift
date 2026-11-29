import Foundation

/// Deep links into FU Mail (`fumail://triage` and `fumail://open?chat=<conversationID>`).
public enum DeepLink: Equatable, Sendable {
    case triage
    case chat(Conversation.ID)

    public init?(url: URL) {
        guard url.scheme?.lowercased() == "fumail",
              let host = url.host()?.lowercased() else { return nil }
        switch host {
        case "triage":
            self = .triage
        case "open":
            guard let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "chat" })?.value,
                  let id = Conversation.ID(uuidString: raw) else { return nil }
            self = .chat(id)
        default:
            return nil
        }
    }

    /// Finds the target conversation once the list is loaded; returns nil if no match exists.
    public func resolve(in conversations: [ConversationListItem]) -> Conversation.ID? {
        switch self {
        case .triage:
            conversations.first {
                $0.title.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("Triage") == .orderedSame
            }?.id
        case .chat(let id):
            conversations.first { $0.id == id }?.id
        }
    }
}
