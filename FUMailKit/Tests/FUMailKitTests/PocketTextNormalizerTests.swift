import Foundation
import Testing
@testable import FUMailKit

@Suite
struct PocketTextNormalizerTests {
    @Test func normalizesTimesWithUppercasePeriod() {
        #expect(PocketTextNormalizer.normalize("Meet at 9:00 pm.") == "Meet at nine PM.")
        #expect(PocketTextNormalizer.normalize("12:00 am") == "twelve AM")
        #expect(PocketTextNormalizer.normalize("At 9:05 a.m. sharp") == "At nine oh five AM sharp")
        #expect(PocketTextNormalizer.normalize("10:30 pm") == "ten thirty PM")
        #expect(PocketTextNormalizer.normalize("17:00") == "five PM")
        #expect(PocketTextNormalizer.normalize("09:00") == "nine o'clock")
        #expect(PocketTextNormalizer.normalize("14:45") == "two forty-five PM")
        #expect(PocketTextNormalizer.normalize("14:00–15:00") == "two PM to three PM")
        #expect(PocketTextNormalizer.normalize("2pm") == "two PM")
    }

    @Test func normalizesCurrencyAndPercentages() {
        #expect(PocketTextNormalizer.normalize("Total is $42.50.") == "Total is forty-two dollars and fifty cents.")
        #expect(PocketTextNormalizer.normalize("Save $10 today") == "Save ten dollars today")
        #expect(PocketTextNormalizer.normalize("$1.01") == "one dollar and one cent")
        #expect(PocketTextNormalizer.normalize("Up 15% today") == "Up fifteen percent today")
    }

    @Test func normalizesOrdinalsYearsAndDecimals() {
        #expect(PocketTextNormalizer.normalize("1st, 2nd, 3rd, 21st") == "first, second, third, twenty-first")
        #expect(PocketTextNormalizer.normalize("In 2026 and 1995 and 2000") == "In twenty twenty-six and nineteen ninety-five and two thousand")
        #expect(PocketTextNormalizer.normalize("Version 3.5 is out") == "Version three point five is out")
    }

    @Test func cleansURLsEmailsAndPhonetics() {
        let input = "Check https://www.example.com/path?token=123 or email bob.smith@example.com about ignivo."
        let out = PocketTextNormalizer.normalize(input, phonetics: [("ignivo", "ig-nee-voh")])
        #expect(out == "Check example dot com or email bob dot smith at example dot com about ig-nee-voh.")
    }

    @Test func appliesPromptHygienePerChunk() {
        #expect(PocketTextNormalizer.cleanChunk("hello;   world\nagain") == "Hello, world again.")
        #expect(PocketTextNormalizer.cleanChunk("Already done!") == "Already done!")
    }
}
