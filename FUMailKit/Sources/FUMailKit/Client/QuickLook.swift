import Foundation

/// What a Home Screen quick action (long-press on the icon) opens, as the Android app's long-press
/// shortcuts: a card asked for at once, without making a chat. The same requests as the Siri actions.
public enum QuickLook: String, Sendable, Identifiable, CaseIterable {
    /// The quick action's type in Info.plist (UIApplicationShortcutItemType).
    case restOfToday = "rest-of-today"
    case pendingDrafts = "pending-drafts"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .restOfToday: "Rest of today"
        case .pendingDrafts: "Pending drafts"
        }
    }

    var path: String {
        switch self {
        case .restOfToday: RestOfToday.path
        case .pendingDrafts: PendingDrafts.path
        }
    }

    /// The card, or why there isn't one (the same sentences as Siri's).
    public enum Answer: Sendable, Equatable {
        case card(Card)
        case problem(String)
    }

    /// Most items Siri reads out; the rest are counted ("…and 3 more").
    public static let maxReadOutItems = 8

    /// What Siri says when nobody can see the screen (CarPlay, AirPods): the count, then each event's time and title or
    /// each draft's recipient and subject, e.g. "You have 2 events left today: 10:30 am, Supplier call; 1:00 pm, Lunch
    /// with Priya." Read straight from the list (no model, so nothing is made up), at most `maxReadOutItems` items,
    /// with `SpokenText`'s respellings. A problem is said as it is.
    public static func readOut(_ answer: Answer, timeZone: TimeZone = .autoupdatingCurrent,
                               locale: Locale = .autoupdatingCurrent) -> String {
        let count = siriSummary(answer)
        let items: [String]
        switch answer {
        case .card(.events(let card)):
            let time = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone)
            items = card.events.map { event in
                let when = event.allDay ? "all day" : event.start.map { $0.formatted(time) }
                return [when, event.title].compactMap { $0 }.joined(separator: ", ")
            }
        case .card(.draftList(let card)):
            items = card.items.map { draft in
                let first = draft.to.first.map { $0.name.flatMap { $0.isEmpty ? nil : $0 } ?? $0.email } ?? "nobody yet"
                let more = draft.to.count > 1 ? " and \(draft.to.count - 1) more" : ""
                let subject = spokenSubject(draft.subject)
                return "to \(first)\(more), \(subject)"
            }
        case .card, .problem:
            items = []
        }
        guard !items.isEmpty else { return SpokenText.spoken(from: count) }
        let shown = items.prefix(maxReadOutItems).joined(separator: "; ")
        let rest = items.count > maxReadOutItems ? "; and \(items.count - maxReadOutItems) more" : ""
        return SpokenText.spoken(from: "\(count.dropLast()): \(shown)\(rest).")
    }

    /// A subject for reading aloud: without "Re:" / "Fwd:" prefixes, or "no subject".
    static func spokenSubject(_ subject: String) -> String {
        var text = subject.trimmingCharacters(in: .whitespaces)
        while let range = text.range(of: #"^(re|fw|fwd|aw)\s*:\s*"#, options: [.regularExpression, .caseInsensitive]) {
            text.removeSubrange(range)
        }
        return text.isEmpty ? "no subject" : text
    }

    /// Concise count-only summary for Siri / Shortcuts (`IntentDialog`), what Siri says while it shows the list.
    public static func siriSummary(_ answer: Answer) -> String {
        switch answer {
        case .card(.events(let card)):
            switch card.events.count {
            case 0: "Nothing more on today."
            case 1: "You have 1 event left today."
            case let count: "You have \(count) events left today."
            }
        case .card(.draftList(let card)):
            switch card.items.count {
            case 0: "No drafts waiting."
            case 1: "You have 1 pending draft."
            case let count: "You have \(count) pending drafts."
            }
        case .card: ""
        case .problem(let sentence): sentence
        }
    }

    /// The card as the Siri actions word it (one line each), or the problem's sentence.
    public static func lines(_ answer: Answer, timeZone: TimeZone = .autoupdatingCurrent,
                             locale: Locale = .autoupdatingCurrent) -> String {
        switch answer {
        case .card(.events(let card)): RestOfToday.text(card, timeZone: timeZone, locale: locale)
        case .card(.draftList(let card)): PendingDrafts.text(card)
        case .card: ""
        case .problem(let sentence): sentence
        }
    }

    public func fetch(_ transport: any DesktopTransport) async -> Answer {
        do {
            let data = try await transport.send("GET", path, body: nil)
            return switch self {
            case .restOfToday: .card(.events(try APICoding.decoder.decode(EventListCard.self, from: data)))
            case .pendingDrafts: .card(.draftList(try APICoding.decoder.decode(DraftListCard.self, from: data)))
            }
        } catch {
            return .problem(RestOfToday.sentence(for: error, url: transport.display))
        }
    }
}
