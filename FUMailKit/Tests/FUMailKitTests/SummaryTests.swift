import Foundation
import Testing
@testable import FUMailKit

/// Summarise: what the on-device model is asked, and what's said (as the Android app).
struct SummaryTests {
    @Test func theInstructionsAskForStructuredQuickLookSummaries() throws {
        #expect(QuickLook.restOfToday.summaryInstruction.contains("only the events listed above"))
        #expect(QuickLook.restOfToday.summaryInstruction.contains("exact count of remaining events"))
        #expect(QuickLook.pendingDrafts.summaryInstruction.contains("only the drafts listed above"))
        #expect(QuickLook.pendingDrafts.summaryInstruction.contains("exact count of drafts"))
        for kind in QuickLook.allCases {
            #expect(kind.summaryInstruction.contains("Do not use Markdown, bullet points, or emojis."))
        }

        let drafts = try decode(DraftListCard.self, #"{"items":[{"server":"tb","account":"work","draftID":"9","#
                                + #""to":[{"name":"Bob","email":"bob@x"}],"subject":"Q4","snippet":"Please review attached"}],"problems":[]}"#)
        let prompt = QuickLook.pendingDrafts.summaryPrompt(for: .card(.draftList(drafts)))
        #expect(prompt.contains("Total drafts: 1\n1. To: Bob | Subject: Q4 | Snippet: Please review attached"))
        #expect(!QuickLook.isEmpty(.card(.draftList(drafts))))

        // The lines first, then a blank line and the instruction (small models forget one placed above the text).
        let content = QuickLook.pendingDrafts.summaryContent(for: .card(.draftList(drafts)))
        #expect(content == "Total drafts: 1\n1. To: Bob | Subject: Q4 | Snippet: Please review attached")
        #expect(prompt == content + "\n\n" + QuickLook.pendingDrafts.summaryInstruction)

        let events = try decode(EventListCard.self, #"{"kind":{"days":{"_0":1}},"events":[{"server":"gcal","eventID":"1","title":"Standup","start":"2026-12-06T09:00:00Z","allDay":false,"location":"Room 2","organizedByMe":false,"recurring":false}],"problems":[],"duplicatesRemoved":0}"#)
        let eventsContent = QuickLook.restOfToday.summaryContent(for: .card(.events(events)), timeZone: TimeZone(secondsFromGMT: 0)!)
        #expect(eventsContent == "Total remaining events: 1\n1. 09:00 - Standup (Room 2)")

        let emptyDrafts = try decode(DraftListCard.self, #"{"items":[],"problems":[]}"#)
        #expect(QuickLook.isEmpty(.card(.draftList(emptyDrafts))))
    }

    @Test func theModelGetsTheSiriLinesWithTheRealSpelling() throws {
        let drafts = try decode(DraftListCard.self, #"{"items":[{"server":"tb","account":"work","draftID":"9","#
                                + #""to":[{"name":"Bob","email":"bob@x"},{"email":"c@x"}],"subject":"Traceforce plan"}],"problems":[]}"#)
        #expect(QuickLook.lines(.card(.draftList(drafts))) == "To Bob +1: Traceforce plan (work)")
        let none = try decode(EventListCard.self, #"{"kind":{"days":{"_0":1}},"events":[],"problems":[],"duplicatesRemoved":0}"#)
        #expect(QuickLook.lines(.card(.events(none))) == RestOfToday.text(none))
        #expect(QuickLook.lines(.problem("Can't reach the Mac.")) == "Can't reach the Mac.")
    }

    @Test func theSummaryIsSaidWhenThereIsOneElseTheList() {
        let list = "14:00–15:00 Traceforce review\n16:00–16:30 Call Bob"
        #expect(SpokenText.spoken(summary: "Traceforce at 2, then you're free.", else: list) == "Traceforce at 2, then you're free.")
        #expect(SpokenText.spoken(summary: nil, else: list) == "14:00–15:00 Traceforce review. 16:00–16:30 Call Bob")
        #expect(SpokenText.spoken(summary: "  \n", else: list) == "14:00–15:00 Traceforce review. 16:00–16:30 Call Bob")
    }

    @Test func speakerButtonShowsOnlyForNonEmptySummary() {
        #expect(!QuickLook.canReadAloud(nil))
        #expect(!QuickLook.canReadAloud(""))
        #expect(!QuickLook.canReadAloud("  \n\t "))
        #expect(QuickLook.canReadAloud("You have 1 pending draft."))
    }
}
