import Foundation
import Testing
@testable import FUMailKit

struct SpokenTextTests {
    @Test func respellsWholeWordsIgnoringCase() {
        let sounds = ["Traceforce": "Trace force"]
        #expect(SpokenText.spoken(from: "10:30 am, Traceforce review; to Bob, TRACEFORCE plan; Traceforce's roadmap",
                                  sounds: sounds)
                == "10:30 am, Trace force review; to Bob, Trace force plan; Trace force's roadmap")
    }

    @Test func onlyWholeWordsAndNothingElse() {
        let sounds = ["Traceforce": "Trace force"]
        #expect(SpokenText.spoken(from: "Traceforces2 and NoTraceforce", sounds: sounds) == "Traceforces2 and NoTraceforce")
        #expect(SpokenText.spoken(from: "Nothing more on today.", sounds: [:]) == "Nothing more on today.")
    }
}
