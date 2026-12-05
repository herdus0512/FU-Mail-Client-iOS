import Foundation

/// Unigram tokenizer for Kyutai Pocket TTS (`pocket_tokenizer.json`, Hugging Face `tokenizers` format)
/// with SentencePiece-style `▁` Metaspace normalization and sentence chunking for 128-frame Mimi decoding.
public struct PocketTokenizer: Sendable {
    private let scores: [String: Double]
    private let ids: [String: Int32]
    private let unkID: Int32
    private let maxPieceLength: Int

    public init(data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocab = model["vocab"] as? [[Any]]
        else {
            throw NSError(domain: "PocketTokenizer", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid pocket_tokenizer.json structure."
            ])
        }

        let unk = (model["unk_id"] as? NSNumber)?.int32Value ?? 0
        var scoreMap: [String: Double] = [:]
        var idMap: [String: Int32] = [:]
        scoreMap.reserveCapacity(vocab.count)
        idMap.reserveCapacity(vocab.count)
        var maxLen = 1

        for (index, entry) in vocab.enumerated() {
            guard entry.count >= 2, let piece = entry[0] as? String else { continue }
            let score = (entry[1] as? NSNumber)?.doubleValue ?? -100.0
            scoreMap[piece] = score
            idMap[piece] = Int32(index)
            if piece.count > maxLen { maxLen = piece.count }
        }

        self.scores = scoreMap
        self.ids = idMap
        self.unkID = unk
        self.maxPieceLength = maxLen
    }

    /// Encodes text using Metaspace (`▁`) normalization and Viterbi Unigram segmentation.
    public func encode(_ text: String) -> [Int32] {
        let collapsed = text
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return [] }

        let normalized = "\u{2581}" + collapsed.replacingOccurrences(of: " ", with: "\u{2581}")
        let chars = Array(normalized)
        let n = chars.count

        var bestScore = [Double](repeating: -.infinity, count: n + 1)
        var backLen = [Int](repeating: 1, count: n + 1)
        bestScore[0] = 0

        for i in 0..<n {
            guard bestScore[i].isFinite else { continue }
            let upper = min(n, i + maxPieceLength)
            var matched = false
            for j in (i + 1)...upper {
                let piece = String(chars[i..<j])
                if let pieceScore = scores[piece] {
                    matched = true
                    let candidate = bestScore[i] + pieceScore
                    if candidate > bestScore[j] {
                        bestScore[j] = candidate
                        backLen[j] = j - i
                    }
                }
            }
            if !matched {
                let candidate = bestScore[i] - 100.0
                if candidate > bestScore[i + 1] {
                    bestScore[i + 1] = candidate
                    backLen[i + 1] = 1
                }
            }
        }

        var tokens: [Int32] = []
        var cursor = n
        while cursor > 0 {
            let len = backLen[cursor]
            let start = cursor - len
            let piece = String(chars[start..<cursor])
            tokens.append(ids[piece] ?? unkID)
            cursor = start
        }
        return tokens.reversed()
    }

    /// Splits text into sentence-aligned chunks under `maxChars` so each chunk fits inside
    /// `mimiChunkFrames = 128` (~10.2 s at 12.5 Hz) and `maxSeqLen = 512`.
    public static func chunkText(_ text: String, maxChars: Int = 180) -> [String] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: ". ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }

        // Split into sentences on [.!?] followed by whitespace.
        var sentences: [String] = []
        var start = normalized.startIndex
        var idx = normalized.startIndex
        while idx < normalized.endIndex {
            let ch = normalized[idx]
            let next = normalized.index(after: idx)
            if (ch == "." || ch == "!" || ch == "?"),
               next == normalized.endIndex || normalized[next].isWhitespace {
                let slice = normalized[start..<next].trimmingCharacters(in: .whitespaces)
                if !slice.isEmpty { sentences.append(slice) }
                start = next
            }
            idx = next
        }
        if start < normalized.endIndex {
            let tail = normalized[start...].trimmingCharacters(in: .whitespaces)
            if !tail.isEmpty { sentences.append(tail) }
        }

        var chunks: [String] = []
        var current = ""
        for sentence in sentences {
            if sentence.count > maxChars {
                if !current.isEmpty {
                    chunks.append(current)
                    current = ""
                }
                for word in sentence.split(separator: " ") {
                    if current.isEmpty {
                        current = String(word)
                    } else if current.count + 1 + word.count <= maxChars {
                        current += " " + word
                    } else {
                        chunks.append(current)
                        current = String(word)
                    }
                }
                continue
            }
            if current.isEmpty {
                current = sentence
            } else if current.count + 1 + sentence.count <= maxChars {
                current += " " + sentence
            } else {
                chunks.append(current)
                current = sentence
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}
