import Foundation
import FUShared

public enum Card: Sendable, Hashable {
    case emailList(EmailListCard)
    case thread(ThreadCard)
    case draftList(DraftListCard)
    case draft(DraftCard)
    case events(EventListCard)
    case suggestedNote(SuggestedNoteCard)
    case notes(NotesCard)
    case crm(CRMCard)
    case noteView(NoteViewCard)
    case tasks(TaskListCard)
    case taskDraft(TaskDraftCard)
    case taskChange(TaskChangeCard)
    /// The triage review cards: the Mac sends them only to a device in its `api.full_triage`.
    case spam(SpamCard)
    case clean(CleanCard)
    case repliedArchive(RepliedArchiveCard)
    /// A kind this version doesn't know (from a newer Mac), or one it couldn't read. Shown as a note
    /// instead of failing the message.
    case unsupported(String)
}

/// The same JSON as Swift's synthesized `Codable` on the Mac: `{"thread":{"_0":{…}}}`.
extension Card: Codable {
    private struct CaseKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private enum ValueKey: String, CodingKey { case _0 }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CaseKey.self)
        guard let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "A card with no kind."))
        }
        func value<T: Decodable>(_ type: T.Type) -> T? {
            try? container.nestedContainer(keyedBy: ValueKey.self, forKey: key).decode(type, forKey: ._0)
        }
        let card: Card? = switch key.stringValue {
        case "emailList": value(EmailListCard.self).map(Card.emailList)
        case "thread": value(ThreadCard.self).map(Card.thread)
        case "draftList": value(DraftListCard.self).map(Card.draftList)
        case "draft": value(DraftCard.self).map(Card.draft)
        case "events": value(EventListCard.self).map(Card.events)
        case "suggestedNote": value(SuggestedNoteCard.self).map(Card.suggestedNote)
        case "notes": value(NotesCard.self).map(Card.notes)
        case "crm": value(CRMCard.self).map(Card.crm)
        case "noteView": value(NoteViewCard.self).map(Card.noteView)
        case "tasks": value(TaskListCard.self).map(Card.tasks)
        case "taskDraft": value(TaskDraftCard.self).map(Card.taskDraft)
        case "taskChange": value(TaskChangeCard.self).map(Card.taskChange)
        case "spam": value(SpamCard.self).map(Card.spam)
        case "clean": value(CleanCard.self).map(Card.clean)
        case "repliedArchive": value(RepliedArchiveCard.self).map(Card.repliedArchive)
        default: nil
        }
        self = card ?? .unsupported(key.stringValue)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CaseKey.self)
        func put<T: Encodable>(_ name: String, _ value: T) throws {
            var nested = container.nestedContainer(keyedBy: ValueKey.self, forKey: CaseKey(stringValue: name))
            try nested.encode(value, forKey: ._0)
        }
        switch self {
        case .emailList(let card): try put("emailList", card)
        case .thread(let card): try put("thread", card)
        case .draftList(let card): try put("draftList", card)
        case .draft(let card): try put("draft", card)
        case .events(let card): try put("events", card)
        case .suggestedNote(let card): try put("suggestedNote", card)
        case .notes(let card): try put("notes", card)
        case .crm(let card): try put("crm", card)
        case .noteView(let card): try put("noteView", card)
        case .tasks(let card): try put("tasks", card)
        case .taskDraft(let card): try put("taskDraft", card)
        case .taskChange(let card): try put("taskChange", card)
        case .spam(let card): try put("spam", card)
        case .clean(let card): try put("clean", card)
        case .repliedArchive(let card): try put("repliedArchive", card)
        case .unsupported(let name):
            _ = container.nestedContainer(keyedBy: ValueKey.self, forKey: CaseKey(stringValue: name))
        }
    }
}
