import Foundation

/// One step of the offline Gemma model (the app's CoreML `prefill` / `decode` functions sharing one KV-cache state).
public protocol GemmaStepModel: Sendable {
    /// Feeds exactly `prefillChunk` tokens starting at `position`. Its outputs are ignored.
    func prefill(_ tokens: [Int32], at position: Int) async throws
    /// Feeds one token at `position` and returns the most likely next token (greedy).
    func decode(_ token: Int32, at position: Int) async throws -> Int32
}

/// The model parameters read from the bundle's `manifest.json`.
public struct GemmaGenerationConfig: Sendable, Equatable {
    public var contextLength: Int
    public var prefillChunk: Int
    public var bosTokenId: Int32
    public var stopTokenIds: Set<Int32>
    public var maxNewTokens: Int
    public var chatFormat: String
    /// Text after the assistant header, from the manifest's `promptSuffix` (LFM3: `<think></think>`, which turns its
    /// thinking off); nil adds nothing (LFM2.5). Added tokens in it are encoded as their ids.
    public var promptSuffix: String?

    public init(contextLength: Int, prefillChunk: Int, bosTokenId: Int32, stopTokenIds: Set<Int32>,
                maxNewTokens: Int, chatFormat: String = "chatml", promptSuffix: String? = nil) {
        self.contextLength = contextLength
        self.prefillChunk = prefillChunk
        self.bosTokenId = bosTokenId
        self.stopTokenIds = stopTokenIds
        self.maxNewTokens = maxNewTokens
        self.chatFormat = chatFormat
        self.promptSuffix = promptSuffix
    }
}

/// Builds Gemma's chat prompt and runs greedy generation by the bundle contract (FU-LLM-iOS README → Bundle Contract).
public enum GemmaGenerator {
    public enum GenerationError: Error, LocalizedError {
        case emptyPrompt
        case missingToken(String)

        public var errorDescription: String? {
            switch self {
            case .emptyPrompt: return "the prompt is empty"
            case .missingToken(let token): return "the tokenizer has no \(token)"
            }
        }
    }

    /// Formats the prompt using `config.chatFormat` (`"chatml"` for LFM2.5 and LFM3, `"gemma"` for legacy Gemma). ChatML
    /// ends with `config.promptSuffix` when the bundle has one.
    /// The instruction always stays whole; the user text is cut from its end so `config.maxNewTokens` remain free.
    public static func chatPromptTokens(
        userText: String,
        instruction: String = "",
        tokenizer: GemmaTokenizer,
        config: GemmaGenerationConfig
    ) throws -> [Int32] {
        if config.chatFormat == "gemma" {
            guard let startOfTurn = tokenizer.tokenId("<start_of_turn>") else {
                throw GenerationError.missingToken("<start_of_turn>")
            }
            guard let endOfTurn = tokenizer.tokenId("<end_of_turn>") else {
                throw GenerationError.missingToken("<end_of_turn>")
            }
            let head: [Int32] = [config.bosTokenId, startOfTurn]
            let instructionTokens = instruction.isEmpty ? [] : tokenizer.encode("\n\n" + instruction)
            let tail: [Int32] = instructionTokens + [endOfTurn] + tokenizer.encode("\n") + [startOfTurn]
                + tokenizer.encode("model\n")
            var user = tokenizer.encode("user\n" + userText)
            let budget = config.contextLength - config.maxNewTokens - head.count - tail.count
            guard budget > 0 else { throw GenerationError.emptyPrompt }
            if user.count > budget {
                user.removeLast(user.count - budget)
            }
            return head + user + tail
        }

        // ChatML (`<|startoftext|><|im_start|>user\n{prompt}<|im_end|>\n<|im_start|>assistant\n{promptSuffix}`).
        guard let imStart = tokenizer.tokenId("<|im_start|>") else {
            throw GenerationError.missingToken("<|im_start|>")
        }
        guard let imEnd = tokenizer.tokenId("<|im_end|>") else {
            throw GenerationError.missingToken("<|im_end|>")
        }
        let head: [Int32] = [config.bosTokenId, imStart] + tokenizer.encode("user\n")
        let instructionTokens = instruction.isEmpty ? [] : tokenizer.encode("\n\n" + instruction)
        let tail: [Int32] = instructionTokens + [imEnd] + tokenizer.encode("\n") + [imStart]
            + tokenizer.encode("assistant\n")
            + (config.promptSuffix.map { tokenizer.encode($0, allowSpecialTokens: true) } ?? [])
        var user = tokenizer.encode(userText)
        let budget = config.contextLength - config.maxNewTokens - head.count - tail.count
        guard budget > 0 else { throw GenerationError.emptyPrompt }
        if user.count > budget {
            user.removeLast(user.count - budget)
        }
        return head + user + tail
    }

    /// Feeds the prompt (full `prefillChunk` chunks of every token but the last through `prefill`, the rest through
    /// `decode`), then decodes greedily until a stop token, `maxNewTokens` or the end of the context. Returns the
    /// generated ids without the stop token. `onFirstToken` is called once the prompt is read and the first new token is
    /// known (for Settings → Test Offline Model's time to first word).
    public static func generate(
        promptTokens prompt: [Int32],
        model: some GemmaStepModel,
        config: GemmaGenerationConfig,
        onFirstToken: (@Sendable () -> Void)? = nil
    ) async throws -> [Int32] {
        guard !prompt.isEmpty, prompt.count < config.contextLength else { throw GenerationError.emptyPrompt }
        let chunk = max(1, config.prefillChunk)
        let prefillCount = ((prompt.count - 1) / chunk) * chunk

        var start = 0
        while start < prefillCount {
            try Task.checkCancellation()
            try await model.prefill(Array(prompt[start..<(start + chunk)]), at: start)
            start += chunk
        }

        var nextToken: Int32 = 0
        for position in prefillCount..<prompt.count {
            try Task.checkCancellation()
            nextToken = try await model.decode(prompt[position], at: position)
        }
        onFirstToken?()

        var output: [Int32] = []
        var position = prompt.count
        while !config.stopTokenIds.contains(nextToken) {
            output.append(nextToken)
            if output.count >= config.maxNewTokens || position >= config.contextLength { break }
            try Task.checkCancellation()
            nextToken = try await model.decode(nextToken, at: position)
            position += 1
        }
        return output
    }

    /// Tidies a small model's summary for reading aloud: drops a lead-in line such as "Here's a summary:", Markdown
    /// emphasis and bullets, and joins the lines with single spaces. Any `<think>…</think>` reasoning (LFM3's thinking is
    /// turned off by the prompt; this is a safety net) is removed first.
    public static func cleanSummary(_ text: String) -> String {
        var text = text.replacingOccurrences(
            of: "<think>[\\s\\S]*?</think>", with: "", options: .regularExpression
        )
        for tag in ["<think>", "</think>"] {
            text = text.replacingOccurrences(of: tag, with: "")
        }
        var lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if lines.count > 1, let first = lines.first, first.hasSuffix(":") {
            lines.removeFirst()
        }
        return lines
            .map { line in
                var line = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
                for bullet in ["- ", "* ", "• "] where line.hasPrefix(bullet) {
                    line.removeFirst(bullet.count)
                }
                return line.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
            }
            .joined(separator: " ")
    }
}
