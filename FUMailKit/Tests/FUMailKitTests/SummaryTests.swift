import Foundation
import Testing
@testable import FUMailKit

/// Summarise: what the on-device model is asked, and what's said (as the Android app).
struct SummaryTests {
    @Test func theInstructionsAskForElaborateQuickLookSummaries() throws {
        #expect(QuickLook.restOfToday.summaryInstruction.contains("which events block which times"))
        #expect(QuickLook.pendingDrafts.summaryInstruction.contains("who each draft is to and what the subject is"))
        #expect(QuickLook.restOfToday.summaryInstruction.contains("each under 18 words"))
        #expect(QuickLook.pendingDrafts.summaryInstruction.contains("Do not use Markdown, bullet points, or emojis."))

        let drafts = try decode(DraftListCard.self, #"{"items":[{"server":"tb","account":"work","draftID":"9","#
                                + #""to":[{"name":"Bob","email":"bob@x"}],"subject":"Q4"}],"problems":[]}"#)
        let prompt = QuickLook.pendingDrafts.summaryPrompt(for: .card(.draftList(drafts)))
        #expect(prompt.contains("Total drafts: 1\n1. To Bob: Q4 (work)"))
        #expect(!QuickLook.isEmpty(.card(.draftList(drafts))))

        // The lines first, then a blank line and the instruction (a 1B model forgets one placed above the text).
        let content = QuickLook.pendingDrafts.summaryContent(for: .card(.draftList(drafts)))
        #expect(content == "Total drafts: 1\n1. To Bob: Q4 (work)")
        #expect(prompt == content + "\n\n" + QuickLook.pendingDrafts.summaryInstruction)
        #expect(QuickLook.pendingDrafts.summaryInstruction.hasPrefix("Above are my unsent email drafts"))
        #expect(QuickLook.restOfToday.summaryInstruction.hasPrefix("Above is what's left on my calendar"))
        for kind in QuickLook.allCases {
            #expect(kind.summaryInstruction.contains("Do not state a different count."))
        }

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
