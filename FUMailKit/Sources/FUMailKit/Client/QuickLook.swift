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

    /// Task-specific instruction placed after the numbered list so small on-device models stay grounded.
    public var summaryInstruction: String {
        switch self {
        case .restOfToday:
            "Answer for reading aloud using only the events listed above. State the exact count of remaining events "
                + "and briefly read each one with its time and title. Do not invent events, times, or details. "
                + "Do not use Markdown, bullet points, or emojis."
        case .pendingDrafts:
            "Answer for reading aloud using only the drafts listed above. State the exact count of drafts "
                + "and briefly describe each draft's recipient and subject. Do not invent drafts, recipients, or details. "
                + "Do not use Markdown, bullet points, or emojis."
        }
    }

    /// What the model is given: the lines, a blank line, then the instruction.
    public func summaryPrompt(_ lines: String) -> String { "\(lines)\n\n\(summaryInstruction)" }

    /// Whether the card has zero items (so no on-device summary is needed).
    public static func isEmpty(_ answer: Answer) -> Bool {
        switch answer {
        case .card(.events(let card)): card.events.isEmpty
        case .card(.draftList(let card)): card.items.isEmpty
        default: false
        }
    }

    /// Numbered prompt with the exact count (and current time for calendar) so the on-device model never miscounts:
    /// `summaryContent`, a blank line, then `summaryInstruction`.
    public func summaryPrompt(for answer: Answer, now: Date = .now, timeZone: TimeZone = .autoupdatingCurrent,
                              locale: Locale = .autoupdatingCurrent) -> String {
        summaryPrompt(summaryContent(for: answer, now: now, timeZone: timeZone, locale: locale))
    }

    /// Pre-counted, numbered structured list (`Total remaining events: N` or `Total drafts: N`) without the
    /// instruction. The offline LFM model gets this and the instruction separately, so any cut takes from the list, never the instruction.
    public func summaryContent(for answer: Answer, now: Date = .now, timeZone: TimeZone = .autoupdatingCurrent,
                               locale: Locale = .autoupdatingCurrent) -> String {
        switch answer {
        case .card(.events(let card)):
            let timeStyle = Date.FormatStyle(locale: Locale(identifier: "en_GB"), timeZone: timeZone)
                .hour(.twoDigits(amPM: .omitted))
                .minute(.twoDigits)
            let rows = card.events.enumerated().map { index, event -> String in
                let when = event.allDay
                    ? "All day"
                    : (event.start?.formatted(timeStyle) ?? "Scheduled")
                let location = event.location.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
                    .map { " (\($0))" } ?? ""
                return "\(index + 1). \(when) - \(event.title)\(location)"
            }
            return (["Total remaining events: \(card.events.count)"] + rows).joined(separator: "\n")
        case .card(.draftList(let card)):
            let rows = card.items.enumerated().map { index, draft -> String in
                let first = draft.to.first.map { $0.name.flatMap { $0.isEmpty ? nil : $0 } ?? $0.email } ?? "(no recipient)"
                let more = draft.to.count > 1 ? " +\(draft.to.count - 1)" : ""
                let subject = draft.subject.isEmpty ? "(no subject)" : draft.subject
                var line = "\(index + 1). To: \(first)\(more) | Subject: \(subject)"
                if let snippet = draft.snippet?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                    let collapsed = snippet.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    let short = collapsed.count > 120 ? String(collapsed.prefix(120)) + "…" : collapsed
                    line += " | Snippet: \(short)"
                }
                return line
            }
            return (["Total drafts: \(card.items.count)"] + rows).joined(separator: "\n")
        default:
            return Self.lines(answer, timeZone: timeZone, locale: locale)
        }
    }

    /// Concise count-only summary for Siri / Shortcuts (`IntentDialog`).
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

    /// Whether a summary has speakable text (so the Read aloud button should appear).
    public static func canReadAloud(_ summary: String?) -> Bool {
        guard let summary else { return false }
        return !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
