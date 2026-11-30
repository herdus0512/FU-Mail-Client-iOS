import Foundation

/// Converts English text into Kokoro-82M IPA token chunks, applying `customIPA` overrides first,
/// then `en_us_lexicon.json`, then a lightweight deterministic G2P fallback.
public struct KokoroPhonemizer: Sendable {
    public static let bucketSize = 128
    public static let maxFrames = 512
    public static let samplesPerFrame = 600
    public static let sampleRate = 24_000

    public let vocab: [String: Int]
    public let lexicon: [String: String]
    private let customMap: [String: String]

    public init(
        vocab: [String: Int],
        lexicon: [String: String],
        customIPA: [(word: String, ipa: String)] = []
    ) {
        self.vocab = vocab
        self.lexicon = lexicon
        var map: [String: String] = [:]
        for (word, ipa) in customIPA {
            let key = word.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let cleanIPA = ipa.replacingOccurrences(of: ".", with: "")
            if !key.isEmpty, !cleanIPA.isEmpty {
                map[key] = cleanIPA
            }
        }
        self.customMap = map
    }

    public func phonemize(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "—", with: ", ")
            .replacingOccurrences(of: "–", with: ", ")

        let pattern = #"[A-Za-z0-9]+(?:'[A-Za-z]+)?|[.,!?;:]+|\s+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return "" }
        let nsRange = NSRange(normalized.startIndex..., in: normalized)
        var out = ""

        for match in regex.matches(in: normalized, range: nsRange) {
            guard let range = Range(match.range, in: normalized) else { continue }
            let token = String(normalized[range])
            if token.allSatisfy(\.isWhitespace) {
                if !out.isEmpty, out.last != " " {
                    out.append(" ")
                }
            } else if token.allSatisfy({ ".,!?;:".contains($0) }) {
                out.append(token)
            } else if let expanded = expandNumberToken(token) {
                out.append(expanded.map { wordToIPA($0) }.joined(separator: " "))
            } else {
                out.append(wordToIPA(token))
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func chunkTokenIDs(from ipa: String, bucketSize: Int = KokoroPhonemizer.bucketSize) -> [[Int32]] {
        // Cap content below the 128-token bucket so chunks stay under MAX_FRAMES (512) while keeping sentences intact.
        let maxContent = min(105, max(1, bucketSize - 2))
        let sentences = splitUnits(ipa, delimiters: [".", "!", "?"])
        var chunks: [[Int32]] = []
        var current: [Int32] = []
        let spaceID = vocab[" "].map(Int32.init)

        func appendUnit(_ ids: [Int32]) {
            guard !ids.isEmpty else { return }
            if ids.count > maxContent {
                if !current.isEmpty {
                    chunks.append([0] + current + [0])
                    current = []
                }
                var start = 0
                while start < ids.count {
                    let end = min(start + maxContent, ids.count)
                    chunks.append([0] + Array(ids[start..<end]) + [0])
                    start = end
                }
                return
            }
            let extra = (!current.isEmpty && spaceID != nil) ? 1 : 0
            if current.count + extra + ids.count > maxContent {
                chunks.append([0] + current + [0])
                current = ids
            } else {
                if !current.isEmpty, let spaceID {
                    current.append(spaceID)
                }
                current.append(contentsOf: ids)
            }
        }

        for sentence in sentences {
            let sentenceIDs = sentence.compactMap { ch -> Int32? in
                guard let id = vocab[String(ch)] else { return nil }
                return Int32(id)
            }
            guard !sentenceIDs.isEmpty else { continue }
            if sentenceIDs.count <= maxContent {
                appendUnit(sentenceIDs)
            } else {
                // Only split on commas/semicolons when a single sentence exceeds maxContent.
                for clause in splitUnits(sentence, delimiters: [".", "!", "?", ";", ","]) {
                    let clauseIDs = clause.compactMap { ch -> Int32? in
                        guard let id = vocab[String(ch)] else { return nil }
                        return Int32(id)
                    }
                    appendUnit(clauseIDs)
                }
            }
        }

        if !current.isEmpty {
            chunks.append([0] + current + [0])
        }
        return chunks
    }

    public static func buildAlignmentMatrix(
        predDur: [Int32],
        tokenCount: Int,
        bucketSize: Int = KokoroPhonemizer.bucketSize,
        maxFrames: Int = KokoroPhonemizer.maxFrames
    ) -> (matrix: [Float], activeFrames: Int) {
        var matrix = [Float](repeating: 0, count: bucketSize * maxFrames)
        var frameIdx = 0
        let limit = min(tokenCount, min(bucketSize, predDur.count))
        for tokIdx in 0..<limit {
            let dur = max(1, Int(predDur[tokIdx]))
            let end = min(frameIdx + dur, maxFrames)
            if frameIdx < end {
                let rowBase = tokIdx * maxFrames
                for f in frameIdx..<end {
                    matrix[rowBase + f] = 1.0
                }
            }
            frameIdx = end
            if frameIdx >= maxFrames { break }
        }
        return (matrix, frameIdx)
    }

    private func splitUnits(_ ipa: String, delimiters: Set<Character>) -> [String] {
        var result: [String] = []
        var current = ""
        let chars = Array(ipa)
        for (i, ch) in chars.enumerated() {
            current.append(ch)
            let isBoundary = i + 1 == chars.count || chars[i + 1].isWhitespace || delimiters.contains(chars[i + 1]) || ".!?;,".contains(chars[i + 1])
            if delimiters.contains(ch) && isBoundary {
                let trimmed = current.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { result.append(trimmed) }
                current = ""
            }
        }
        let tail = current.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { result.append(tail) }
        return result
    }

    private func wordToIPA(_ word: String) -> String {
        let lower = word.lowercased()
        if let custom = customMap[lower] { return custom }
        if let hit = lexicon[lower] { return hit }

        if lower.hasSuffix("'s"), let stem = lexicon[String(lower.dropLast(2))] {
            return stem + "z"
        }
        if lower.hasSuffix("s"), lower.count > 2, let stem = lexicon[String(lower.dropLast())] {
            let sibilant = lower.hasSuffix("ses") || lower.hasSuffix("xes") || lower.hasSuffix("zes")
                || lower.hasSuffix("ches") || lower.hasSuffix("shes")
            return stem + (sibilant ? "ɪz" : "z")
        }
        if lower.hasSuffix("ed"), lower.count > 3, let stem = lexicon[String(lower.dropLast(2))] {
            return stem + "d"
        }
        if lower.hasSuffix("ing"), lower.count > 4, let stem = lexicon[String(lower.dropLast(3))] {
            return stem + "ɪŋ"
        }
        if lower.count >= 6 {
            let chars = Array(lower)
            for split in 3...(chars.count - 3) {
                let left = String(chars[0..<split])
                let right = String(chars[split...])
                if let leftIPA = lexicon[left], let rightIPA = lexicon[right] {
                    return leftIPA + rightIPA
                }
            }
        }
        return fallbackG2P(lower)
    }

    private func expandNumberToken(_ token: String) -> [String]? {
        let lower = token.lowercased()
        var digitsPart = lower
        var isOrdinal = false
        for suffix in ["st", "nd", "rd", "th"] where lower.hasSuffix(suffix) {
            digitsPart = String(lower.dropLast(2))
            isOrdinal = true
            break
        }
        guard !digitsPart.isEmpty, digitsPart.allSatisfy(\.isNumber) else { return nil }
        guard let value = Int(digitsPart), digitsPart.count <= 6 else {
            let digitWords = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
            return digitsPart.compactMap { ch in
                ch.wholeNumberValue.map { digitWords[$0] }
            }
        }
        if isOrdinal {
            return numberToWords(value, ordinal: true)
        }
        if digitsPart.count == 4 && (1900...2099).contains(value) {
            if value == 2000 { return ["two", "thousand"] }
            if (2001...2009).contains(value) {
                return ["two", "thousand"] + numberToWords(value % 100, ordinal: false)
            }
            let hi = value / 100
            let lo = value % 100
            let hiWords = numberToWords(hi, ordinal: false)
            let loWords = lo == 0 ? ["hundred"] : (lo < 10 ? ["oh"] + numberToWords(lo, ordinal: false) : numberToWords(lo, ordinal: false))
            return hiWords + loWords
        }
        return numberToWords(value, ordinal: false)
    }

    private func numberToWords(_ n: Int, ordinal: Bool) -> [String] {
        let ones = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
                    "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen",
                    "seventeen", "eighteen", "nineteen"]
        let ordOnes = ["zeroth", "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth",
                       "tenth", "eleventh", "twelfth", "thirteenth", "fourteenth", "fifteenth", "sixteenth",
                       "seventeenth", "eighteenth", "nineteenth"]
        let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]
        let ordTens = ["", "", "twentieth", "thirtieth", "fortieth", "fiftieth", "sixtieth", "seventieth", "eightieth", "ninetieth"]

        if n < 20 { return [ordinal ? ordOnes[n] : ones[n]] }
        if n < 100 {
            let t = n / 10
            let r = n % 10
            if r == 0 { return [ordinal ? ordTens[t] : tens[t]] }
            return [tens[t], ordinal ? ordOnes[r] : ones[r]]
        }
        if n < 1000 {
            let h = n / 100
            let r = n % 100
            if r == 0 { return [ones[h], ordinal ? "hundredth" : "hundred"] }
            return [ones[h], "hundred"] + numberToWords(r, ordinal: ordinal)
        }
        let th = n / 1000
        let r = n % 1000
        let prefix = numberToWords(th, ordinal: false)
        if r == 0 { return prefix + [ordinal ? "thousandth" : "thousand"] }
        return prefix + ["thousand"] + numberToWords(r, ordinal: ordinal)
    }

    private func fallbackG2P(_ word: String) -> String {
        let chars = Array(word)
        var out = ""
        var i = 0
        while i < chars.count {
            let rem = String(chars[i...])
            if rem.hasPrefix("tion") { out += "ʃən"; i += 4; continue }
            if rem.hasPrefix("ch") { out += "tʃ"; i += 2; continue }
            if rem.hasPrefix("sh") { out += "ʃ"; i += 2; continue }
            if rem.hasPrefix("th") { out += "θ"; i += 2; continue }
            if rem.hasPrefix("ng") { out += "ŋ"; i += 2; continue }
            if rem.hasPrefix("ph") { out += "f"; i += 2; continue }
            if rem.hasPrefix("qu") { out += "kw"; i += 2; continue }
            if rem.hasPrefix("ee") || rem.hasPrefix("ea") { out += "iː"; i += 2; continue }
            if rem.hasPrefix("oo") { out += "uː"; i += 2; continue }
            switch chars[i] {
            case "a": out += "æ"
            case "b": out += "b"
            case "c": out += (i + 1 < chars.count && "eiy".contains(chars[i + 1])) ? "s" : "k"
            case "d": out += "d"
            case "e": out += (i == chars.count - 1 && chars.count > 2) ? "" : "ɛ"
            case "f": out += "f"
            case "g": out += "ɡ"
            case "h": out += "h"
            case "i": out += "ɪ"
            case "j": out += "dʒ"
            case "k": out += "k"
            case "l": out += "l"
            case "m": out += "m"
            case "n": out += "n"
            case "o": out += "ɑ"
            case "p": out += "p"
            case "q": out += "k"
            case "r": out += "ɹ"
            case "s": out += "s"
            case "t": out += "t"
            case "u": out += "ʌ"
            case "v": out += "v"
            case "w": out += "w"
            case "x": out += "ks"
            case "y": out += (i == 0) ? "j" : "i"
            case "z": out += "z"
            default: break
            }
            i += 1
        }
        return out
    }
}
