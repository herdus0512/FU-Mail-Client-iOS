import Foundation
import XCTest
@testable import FUMailKit

final class GemmaTokenizerTests: XCTestCase {
    /// A tiny tokenizer.json in Gemma's layout: Replace(" " → "▁") normalizer, BPE with byte fallback, added tokens.
    private func makeTokenizer() throws -> GemmaTokenizer {
        var vocab: [String: Int] = ["<pad>": 0, "<eos>": 1, "<bos>": 2, "<unk>": 3]
        for byte in 0..<256 { vocab[String(format: "<0x%02X>", byte)] = 4 + byte }
        var next = 260
        for token in ["\n", "\n\n", "<start_of_turn>", "<end_of_turn>",
                      "▁", "h", "e", "l", "o", "w", "r", "d", "he", "ll", "llo", "hello", "▁w", "▁wo", "▁wor", "▁world",
                      "▁▁"] {
            vocab[token] = next
            next += 1
        }
        let merges = [["h", "e"], ["l", "l"], ["ll", "o"], ["he", "llo"], ["▁", "w"], ["▁w", "o"], ["▁wo", "r"],
                      ["▁wor", "ld"], ["▁", "▁"]]
        // "ld" isn't in the vocab, so "▁wor" + "l" + "d" stays split.
        func added(_ content: String, special: Bool) -> [String: Any] {
            ["id": vocab[content]!, "content": content, "special": special,
             "single_word": false, "lstrip": false, "rstrip": false, "normalized": false]
        }
        let json: [String: Any] = [
            "added_tokens": [added("<bos>", special: true), added("<eos>", special: true),
                             added("<start_of_turn>", special: true), added("<end_of_turn>", special: true),
                             added("\n", special: false), added("\n\n", special: false)],
            "normalizer": ["type": "Replace", "pattern": ["String": " "], "content": "▁"],
            "model": ["type": "BPE", "unk_token": "<unk>", "byte_fallback": true, "fuse_unk": true,
                      "vocab": vocab, "merges": merges],
        ]
        return try GemmaTokenizer(data: JSONSerialization.data(withJSONObject: json))
    }

    func testMergesBySpaceAndByteFallback() throws {
        let tok = try makeTokenizer()
        let ids = tok.encode("hello world")
        XCTAssertEqual(ids.map { tok.decode([$0]) }, ["hello", " wor", "l", "d"])
        // "é" isn't in the vocab: its two UTF-8 bytes become <0xC3> <0xA9> and decode back to "é".
        let accented = tok.encode("hé")
        XCTAssertEqual(accented.count, 3)
        XCTAssertEqual(tok.decode(accented), "hé")
        XCTAssertEqual(tok.decode(tok.encode("  hello")), "  hello")
        XCTAssertEqual(tok.encode("  ").count, 1)  // "▁▁" merged
    }

    func testAddedTokensSplitLongestFirstAndSpecialsOnlyWhenAllowed() throws {
        let tok = try makeTokenizer()
        let newlines = tok.encode("hello\n\n\nhello")
        XCTAssertEqual(newlines, [tok.tokenId("hello")!, tok.tokenId("\n\n")!, tok.tokenId("\n")!, tok.tokenId("hello")!])
        let literal = tok.encode("<end_of_turn>")
        XCTAssertNotEqual(literal, [tok.tokenId("<end_of_turn>")!])
        XCTAssertEqual(tok.encode("<end_of_turn>", allowSpecialTokens: true), [tok.tokenId("<end_of_turn>")!])
        XCTAssertEqual(tok.decode([2, tok.tokenId("hello")!, 1]), "hello")  // specials skipped
    }

    /// Checks against ids from Hugging Face `tokenizers` for the real Gemma 3 tokenizer. Runs only when
    /// GEMMA_TOKENIZER_JSON points at the bundle's tokenizer.json (it's 33 MB, so it isn't in the repository).
    func testMatchesHuggingFaceOnRealGemmaTokenizer() throws {
        guard let path = ProcessInfo.processInfo.environment["GEMMA_TOKENIZER_JSON"] else {
            throw XCTSkip("Set GEMMA_TOKENIZER_JSON to the Gemma bundle's tokenizer.json to run this.")
        }
        let tok = try GemmaTokenizer(contentsOf: URL(fileURLWithPath: path))
        let cases: [(String, [Int32])] = [
            ("Hello, world!", [9259, 236764, 1902, 236888]),
            ("user\nSummarise this note.\n\n# Pickle AI\n\n- [ ] Follow up with  Sarah on 3 Dec ☕️ 🚀\n\n\n<table> x</table>",
             [2364, 107, 160773, 1117, 672, 5433, 236761, 108, 236865, 204336, 12498, 108, 236772, 870, 4422, 22177, 872,
              607, 138, 65944, 580, 236743, 236800, 3901, 236743, 244360, 238178, 236743, 242015, 109, 168, 1123, 176]),
            ("  leading spaces and trailing  ", [138, 26016, 9952, 532, 45330, 138]),
            ("Ünïcödé café naïve — 東京 𝔘",
             [238194, 236749, 238527, 236755, 55515, 236859, 33443, 120362, 2192, 86459, 236743, 478, 395, 386, 390]),
            ("tabs\tand\r\nwindows lines", [39218, 255968, 624, 251, 107, 33908, 4463]),
        ]
        for (text, expected) in cases {
            XCTAssertEqual(tok.encode(text), expected, text)
            XCTAssertEqual(tok.decode(expected), text)
        }
        XCTAssertEqual(tok.tokenId("<start_of_turn>"), 105)
        XCTAssertEqual(tok.tokenId("<end_of_turn>"), 106)
        let config = GemmaGenerationConfig(contextLength: 4096, prefillChunk: 64, bosTokenId: 2,
                                           stopTokenIds: [1, 106], maxNewTokens: 256, chatFormat: "gemma")
        let prompt = try GemmaGenerator.chatPromptTokens(userText: "Hi", tokenizer: tok, config: config)
        XCTAssertEqual(Array(prompt.prefix(4)), [2, 105, 2364, 107])
        XCTAssertEqual(Array(prompt.suffix(5)), [106, 107, 105, 4368, 107])
    }

    func testByteLevelBPEAndChatMLPrompt() throws {
        var vocab: [String: Int] = [
            "<|endoftext|>": 0, "<|startoftext|>": 1, "<|im_start|>": 6, "<|im_end|>": 7,
            "\n": 10, "Ġ": 11, "h": 12, "i": 13, "u": 14, "s": 15, "e": 16, "r": 17,
            "a": 18, "n": 19, "t": 20, "hi": 21, "Ġhi": 22, "user": 23, "assistant": 24,
        ]
        // Ensure all single-byte UTF-8 letters used in "user\n" and "assistant\n" exist.
        vocab["\u{010A}"] = 10  // ByteLevel newline Ċ
        let json: [String: Any] = [
            "added_tokens": [
                ["id": 0, "content": "<|endoftext|>", "special": true],
                ["id": 1, "content": "<|startoftext|>", "special": true],
                ["id": 6, "content": "<|im_start|>", "special": true],
                ["id": 7, "content": "<|im_end|>", "special": true],
                ["id": 8, "content": "<think>", "special": false],
                ["id": 9, "content": "</think>", "special": false],
            ],
            "pre_tokenizer": ["type": "ByteLevel"],
            "decoder": ["type": "ByteLevel"],
            "model": [
                "type": "BPE",
                "vocab": vocab,
                "merges": [["h", "i"], ["Ġ", "hi"], ["u", "s"], ["us", "e"], ["use", "r"]],
            ],
        ]
        let tok = try GemmaTokenizer(data: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(tok.encode("hi hi"), [21, 22])
        XCTAssertEqual(tok.decode([21, 22]), "hi hi")

        let config = GemmaGenerationConfig(contextLength: 4096, prefillChunk: 64, bosTokenId: 1,
                                           stopTokenIds: [7, 2], maxNewTokens: 256, chatFormat: "chatml")
        let prompt = try GemmaGenerator.chatPromptTokens(userText: "hi", instruction: "hi", tokenizer: tok, config: config)
        XCTAssertEqual(Array(prompt.prefix(2)), [1, 6])
        XCTAssertTrue(prompt.contains(7))
        XCTAssertEqual(prompt.last, 10)

        // LFM3's manifest `promptSuffix`: `<think></think>` as its two ids after "assistant\n"; without one, as above.
        var lfm3 = config
        lfm3.promptSuffix = "<think></think>"
        let withSuffix = try GemmaGenerator.chatPromptTokens(userText: "hi", instruction: "hi", tokenizer: tok, config: lfm3)
        XCTAssertEqual(withSuffix, prompt + [8, 9])
        lfm3.promptSuffix = nil
        XCTAssertEqual(
            try GemmaGenerator.chatPromptTokens(userText: "hi", instruction: "hi", tokenizer: tok, config: lfm3),
            prompt
        )
    }

    func testCleanSummaryDropsThinking() {
        XCTAssertEqual(GemmaGenerator.cleanSummary("<think>\nLet me count.\n</think>\nYou have 3 events left."),
                       "You have 3 events left.")
        XCTAssertEqual(GemmaGenerator.cleanSummary("</think>You have 3 events left."), "You have 3 events left.")
    }
}

final class GemmaGeneratorTests: XCTestCase {
    /// Records the calls and answers `decode` from a script.
    private final class MockModel: GemmaStepModel, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        private var replies: [Int32]

        init(replies: [Int32]) { self.replies = replies }

        var log: [String] { lock.withLock { calls } }

        func prefill(_ tokens: [Int32], at position: Int) async throws {
            lock.withLock { calls.append("prefill \(position) x\(tokens.count)") }
        }

        func decode(_ token: Int32, at position: Int) async throws -> Int32 {
            lock.withLock {
                calls.append("decode \(position)")
                return replies.isEmpty ? 1 : replies.removeFirst()
            }
        }
    }

    private func config(maxNew: Int = 50, context: Int = 4096) -> GemmaGenerationConfig {
        GemmaGenerationConfig(contextLength: context, prefillChunk: 64, bosTokenId: 2, stopTokenIds: [1, 106],
                              maxNewTokens: maxNew)
    }

    func testPrefillRuleFor130Tokens() async throws {
        // 130 prompt tokens: prefill 0 and 64, decode 128 and 129; the last decode's reply is the first output.
        let model = MockModel(replies: [99, 500, 501, 106])
        let output = try await GemmaGenerator.generate(promptTokens: Array(repeating: 7, count: 130), model: model,
                                                       config: config())
        XCTAssertEqual(output, [500, 501])
        XCTAssertEqual(model.log, ["prefill 0 x64", "prefill 64 x64", "decode 128", "decode 129", "decode 130",
                                   "decode 131"])
    }

    func testPrefillRuleFor128And64Tokens() async throws {
        let model128 = MockModel(replies: Array(repeating: 9, count: 64) + [1])
        _ = try await GemmaGenerator.generate(promptTokens: Array(repeating: 7, count: 128), model: model128,
                                              config: config())
        XCTAssertEqual(model128.log.first, "prefill 0 x64")
        XCTAssertEqual(model128.log.filter { $0.hasPrefix("prefill") }.count, 1)
        XCTAssertEqual(model128.log[1], "decode 64")

        let model64 = MockModel(replies: [1])
        let output = try await GemmaGenerator.generate(promptTokens: Array(repeating: 7, count: 64), model: model64,
                                                       config: config())
        XCTAssertEqual(output, [])
        XCTAssertEqual(model64.log.first, "decode 0")
        XCTAssertEqual(model64.log.count, 64)
    }

    func testStopsAtMaxNewTokensAndContextEnd() async throws {
        let capped = MockModel(replies: Array(repeating: 42, count: 100))
        let output = try await GemmaGenerator.generate(promptTokens: [2, 3, 4], model: capped, config: config(maxNew: 5))
        XCTAssertEqual(output, [42, 42, 42, 42, 42])

        let full = MockModel(replies: Array(repeating: 42, count: 100))
        let tail = try await GemmaGenerator.generate(promptTokens: Array(repeating: 7, count: 10), model: full,
                                                     config: config(maxNew: 100, context: 12))
        XCTAssertEqual(tail.count, 3)  // positions 10 and 11 decoded, plus the reply to the prompt
        XCTAssertEqual(full.log.last, "decode 11")
    }
}

final class GemmaPromptLayoutTests: XCTestCase {
    func testInstructionComesAfterTheNoteAndStaysWholeWhenTheNoteIsCut() throws {
        var vocab: [String: Int] = ["<pad>": 0, "<eos>": 1, "<bos>": 2, "<unk>": 3]
        for byte in 0..<256 { vocab[String(format: "<0x%02X>", byte)] = 4 + byte }
        var next = 260
        for token in ["\n", "\n\n", "<start_of_turn>", "<end_of_turn>", "a", "b"] {
            vocab[token] = next
            next += 1
        }
        func added(_ content: String, special: Bool) -> [String: Any] {
            ["id": vocab[content]!, "content": content, "special": special]
        }
        let json: [String: Any] = [
            "added_tokens": [added("<start_of_turn>", special: true), added("<end_of_turn>", special: true),
                             added("\n", special: false), added("\n\n", special: false)],
            "model": ["type": "BPE", "byte_fallback": true, "vocab": vocab, "merges": [[String]]()],
        ]
        let tok = try GemmaTokenizer(data: JSONSerialization.data(withJSONObject: json))
        let a = tok.tokenId("a")!, b = tok.tokenId("b")!

        let config = GemmaGenerationConfig(contextLength: 40, prefillChunk: 64, bosTokenId: 2, stopTokenIds: [1],
                                           maxNewTokens: 10, chatFormat: "gemma")
        let prompt = try GemmaGenerator.chatPromptTokens(userText: String(repeating: "a", count: 100),
                                                         instruction: "bbb", tokenizer: tok, config: config)
        XCTAssertEqual(prompt.count, 30)  // the note was cut to fit 40 - 10
        let instruction = [tok.tokenId("\n\n")!, b, b, b]
        let end = prompt.lastIndex(of: tok.tokenId("<end_of_turn>")!)!
        XCTAssertEqual(Array(prompt[(end - 4)..<end]), instruction)
        XCTAssertEqual(prompt[end - 5], a)
    }
}

final class GemmaSummaryCleanupTests: XCTestCase {
    func testDropsLeadInAndJoinsLines() {
        let raw = "Here's a summary in two short sentences:\n\nTom will send the **API docs** by Friday.  \n- The demo is on 12 December.\n"
        XCTAssertEqual(GemmaGenerator.cleanSummary(raw), "Tom will send the API docs by Friday. The demo is on 12 December.")
        XCTAssertEqual(GemmaGenerator.cleanSummary("Note: one line only:"), "Note: one line only:")
    }
}

final class ZipExtractorTests: XCTestCase {
    func testExtractsDeflatedAndStoredEntries() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zip-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("src/Model.mlmodelc/weights", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        // ~3 MB of repetitive text (deflated, several stream chunks) and a tiny file (stored by zip).
        let big = String(repeating: "Gemma weights line\n", count: 160_000)
        try big.write(to: source.appendingPathComponent("weight.bin"), atomically: true, encoding: .utf8)
        try "x".write(to: root.appendingPathComponent("src/manifest.json"), atomically: true, encoding: .utf8)

        let zipURL = root.appendingPathComponent("bundle.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--norsrc", root.appendingPathComponent("src").path, zipURL.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let out = root.appendingPathComponent("out", isDirectory: true)
        try ZipExtractor.extract(zipURL: zipURL, to: out)
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("Model.mlmodelc/weights/weight.bin"), encoding: .utf8), big)
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("manifest.json"), encoding: .utf8), "x")
    }
}

final class BundleVersionTests: XCTestCase {
    func testComparesDottedVersions() {
        XCTAssertEqual(BundleVersion.compare("2.0.0", "2.1.0"), .orderedAscending)
        XCTAssertEqual(BundleVersion.compare("2.1.0", "2.1.0"), .orderedSame)
        XCTAssertEqual(BundleVersion.compare("2.1", "2.1.0"), .orderedSame)
        XCTAssertEqual(BundleVersion.compare("2.10.0", "2.9.1"), .orderedDescending)
        XCTAssertEqual(BundleVersion.compare("v2.1.0", "2.1.0"), .orderedSame)
        XCTAssertEqual(BundleVersion.compare("1.0.0", "2.1.0"), .orderedAscending)
    }
}
