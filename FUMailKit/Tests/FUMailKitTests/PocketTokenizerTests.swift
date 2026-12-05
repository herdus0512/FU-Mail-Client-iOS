import Foundation
import Testing
@testable import FUMailKit

@Suite
struct PocketTokenizerTests {
    private func makeTokenizer() throws -> PocketTokenizer {
        let json = """
        {
          "model": {
            "unk_id": 0,
            "vocab": [
              ["<unk>", -100.0],
              ["▁", -5.0],
              ["▁hello", -1.0],
              ["▁world", -1.2],
              ["h", -4.0],
              ["e", -4.0],
              ["l", -4.0],
              ["o", -4.0],
              ["!", -3.0]
            ]
          }
        }
        """
        return try PocketTokenizer(data: Data(json.utf8))
    }

    @Test func encodesWithMetaspaceAndViterbiUnigram() throws {
        let tokenizer = try makeTokenizer()
        #expect(tokenizer.encode("  hello   world! ") == [2, 3, 8])
        #expect(tokenizer.encode("hello?") == [2, 0])
        #expect(tokenizer.encode("   \n\t  ").isEmpty)
    }

    @Test func chunksSentencesAndLongWords() {
        let text = "First short sentence.\nSecond sentence! Third very long sentence with enough words to exceed the limit."
        let chunks = PocketTokenizer.chunkText(text, maxChars: 42)
        #expect(chunks == [
            "First short sentence.. Second sentence!",
            "Third very long sentence with enough words",
            "to exceed the limit.",
        ])
    }

    @Test func rejectsMalformedTokenizerJSON() {
        #expect(throws: Error.self) {
            _ = try PocketTokenizer(data: Data(#"{"model":{}}"#.utf8))
        }
    }
}
