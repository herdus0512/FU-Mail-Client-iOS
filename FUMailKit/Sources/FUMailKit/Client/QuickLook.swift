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

    /// What the on-device model is asked for **Summarise** (the exact count is prepended by Swift). It comes
    /// after the lines: a 1B model forgets an instruction placed above the text (FU-LLM-iOS docs/quality-2026-12.md).
    public var summaryInstruction: String {
        switch self {
        case .restOfToday:
            "Above is what's left on my calendar today (with the current time and total count). In one or two "
                + "short, friendly sentences, each under 18 words, tell me which events block which times and when "
                + "I'm free. Do not state a different count. Do not use Markdown, bullet points, or emojis. Don't invent anything."
        case .pendingDrafts:
            "Above are my unsent email drafts (with the exact total count). In one or two short, friendly "
                + "sentences, each under 18 words, tell me who each draft is to and what the subject is. Do not "
                + "state a different count. Do not use Markdown, bullet points, or emojis. Don't invent anything."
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

    /// The numbered lines under the exact count (and current time for calendar), without the instruction. Offline
    /// Gemma gets this and the instruction separately, so a cut for length takes from these lines, never the instruction.
    public func summaryContent(for answer: Answer, now: Date = .now, timeZone: TimeZone = .autoupdatingCurrent,
                               locale: Locale = .autoupdatingCurrent) -> String {
        let rawLines = Self.lines(answer, timeZone: timeZone, locale: locale)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .enumerated()
            .map { "\($0.offset + 1). \($0.element)" }
            .joined(separator: "\n")
        var meta: [String] = []
        switch answer {
        case .card(.events(let card)):
            let timeStyle = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone)
            meta.append("Current time: \(now.formatted(timeStyle))")
            meta.append("Total events: \(card.events.count)")
        case .card(.draftList(let card)):
            meta.append("Total drafts: \(card.items.count)")
        default:
            break
        }
        return meta.isEmpty ? rawLines : meta.joined(separator: "\n") + "\n" + rawLines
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
