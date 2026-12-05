import Foundation

/// A small BPE tokenizer that reads Gemma 3's Hugging Face `tokenizer.json` (shipped unchanged in the offline Gemma
/// bundle built by FU-LLM-iOS) and encodes text the way `tokenizers` does for it:
/// 1. Added tokens (`<start_of_turn>`, newline runs, `<table>`, …) are matched first, longest match from the left,
///    on the raw text.
/// 2. In the text between them, spaces become `▁` (the normalizer); the pre-tokenizer splits nothing after that, so
///    each piece is one BPE "word".
/// 3. Each Unicode scalar starts as its own token (or its UTF-8 bytes as `<0xXX>` tokens when it isn't in the vocab),
///    and the lowest-ranked merge is applied until none apply.
///
/// `encode(_:allowSpecialTokens:)` with `false` (used for note text) doesn't turn a literal `<end_of_turn>` in a note
/// into a control token; it's tokenized as ordinary text.
public final class GemmaTokenizer: @unchecked Sendable {
    public enum LoadError: Error, LocalizedError {
        case invalidFile(String)

        public var errorDescription: String? {
            switch self {
            case .invalidFile(let reason): return "tokenizer.json can't be read (\(reason))."
            }
        }
    }

    private struct AddedToken {
        let scalars: [Unicode.Scalar]
        let id: Int32
        let special: Bool
    }

    /// Keyed by UTF-8 bytes, not `String`: Swift compares strings by canonical equivalence, which would merge
    /// distinct tokens (e.g. `"\u{FEFF}#"` and `"#"`, or precomposed and decomposed accents).
    private struct Key: Hashable {
        let bytes: [UInt8]
        init(_ string: String) { bytes = Array(string.utf8) }
    }

    private let vocab: [Key: Int32]
    private let idToToken: [String]
    /// (left id << 32 | right id) → (merge rank, merged id).
    private let merges: [UInt64: (rank: Int32, id: Int32)]
    /// `<0x00>` … `<0xFF>` token ids, or -1 where the vocab lacks one.
    private let byteTokenIds: [Int32]
    /// Byte value for each byte-fallback token id.
    private let byteForTokenId: [Int32: UInt8]
    private let isByteLevel: Bool
    private static let byteToUnicode: [Unicode.Scalar] = makeByteToUnicode()
    private static let unicodeToByte: [Unicode.Scalar: UInt8] = {
        var map: [Unicode.Scalar: UInt8] = [:]
        for (byte, scalar) in byteToUnicode.enumerated() { map[scalar] = UInt8(byte) }
        return map
    }()
    /// Added tokens by first scalar, longest first.
    private let addedByFirstScalar: [Unicode.Scalar: [AddedToken]]
    private let specialIds: Set<Int32>
    private let unkId: Int32?

    public var vocabularySize: Int { idToToken.count }

    public convenience init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: [.mappedIfSafe]))
    }

    public init(data: Data) throws {
        // Parsed with `TokenizerJSON`, not JSONSerialization: Foundation merges keys that differ only in ways
        // Unicode treats as equivalent (it reads `"\u{FEFF}#"` and `"#"` as one key), which would lose tokens.
        let root = try TokenizerJSON.parse(data)
        guard let model = root["model"] else { throw LoadError.invalidFile("no model") }
        guard (model["type"]?.string ?? "BPE") == "BPE" else {
            throw LoadError.invalidFile("model type \(model["type"]?.string ?? "?") isn't BPE")
        }
        guard case .object(let rawVocab)? = model["vocab"] else { throw LoadError.invalidFile("no vocab") }

        var vocab = [Key: Int32](minimumCapacity: rawVocab.count)
        var idToToken: [String] = []
        func remember(_ token: String, _ id: Int32) {
            guard id >= 0 else { return }
            if Int(id) >= idToToken.count {
                idToToken.append(contentsOf: repeatElement("", count: Int(id) + 1 - idToToken.count))
            }
            idToToken[Int(id)] = token
        }
        for (token, value) in rawVocab {
            guard let number = value.number else { continue }
            let id = Int32(number)
            vocab[Key(token)] = id
            remember(token, id)
        }

        var addedList: [AddedToken] = []
        var specialIds = Set<Int32>()
        for item in root["added_tokens"]?.array ?? [] {
            guard let content = item["content"]?.string, !content.isEmpty,
                  let number = item["id"]?.number
            else { continue }
            let id = Int32(number)
            let special = item["special"]?.bool ?? false
            if special { specialIds.insert(id) }
            addedList.append(AddedToken(scalars: Array(content.unicodeScalars), id: id, special: special))
            if vocab[Key(content)] == nil {
                vocab[Key(content)] = id
                remember(content, id)
            }
        }

        var byteTokenIds = [Int32](repeating: -1, count: 256)
        var byteForTokenId: [Int32: UInt8] = [:]
        for byte in 0..<256 {
            if let id = vocab[Key(String(format: "<0x%02X>", byte))] {
                byteTokenIds[byte] = id
                byteForTokenId[id] = UInt8(byte)
            }
        }

        var merges = [UInt64: (rank: Int32, id: Int32)]()
        let rawMerges = model["merges"]?.array ?? []
        merges.reserveCapacity(rawMerges.count)
        for (rank, entry) in rawMerges.enumerated() {
            let left: String
            let right: String
            if let pair = entry.array, pair.count == 2, let first = pair[0].string, let second = pair[1].string {
                left = first
                right = second
            } else if let line = entry.string, let space = line.unicodeScalars.firstIndex(of: " ") {
                // The older "a b" form.
                left = String(line.unicodeScalars[..<space])
                right = String(line.unicodeScalars[line.unicodeScalars.index(after: space)...])
            } else {
                continue
            }
            guard let leftId = vocab[Key(left)], let rightId = vocab[Key(right)],
                  let mergedId = vocab[Key(left + right)]
            else { continue }
            let key = Self.pairKey(leftId, rightId)
            if merges[key] == nil {
                merges[key] = (Int32(rank), mergedId)
            }
        }

        var byFirst: [Unicode.Scalar: [AddedToken]] = [:]
        for token in addedList {
            byFirst[token.scalars[0], default: []].append(token)
        }
        for key in byFirst.keys {
            byFirst[key]?.sort { $0.scalars.count > $1.scalars.count }
        }

        self.vocab = vocab
        self.idToToken = idToToken
        self.merges = merges
        self.byteTokenIds = byteTokenIds
        self.byteForTokenId = byteForTokenId
        self.isByteLevel = Self.detectByteLevel(root: root)
        self.addedByFirstScalar = byFirst
        self.specialIds = specialIds
        self.unkId = model["unk_token"]?.string.flatMap { vocab[Key($0)] }
    }

    /// The id of a token (e.g. `"<end_of_turn>"`), if the vocab has it.
    public func tokenId(_ token: String) -> Int32? { vocab[Key(token)] }

    /// Token ids for `text`, without a leading `<bos>`.
    public func encode(_ text: String, allowSpecialTokens: Bool = false) -> [Int32] {
        let scalars = Array(text.unicodeScalars)
        var ids: [Int32] = []
        ids.reserveCapacity(scalars.count / 3 + 4)
        var segmentStart = 0
        var i = 0
        while i < scalars.count {
            if let match = addedToken(in: scalars, at: i, allowSpecial: allowSpecialTokens) {
                if segmentStart < i {
                    encodeSegment(scalars[segmentStart..<i], into: &ids)
                }
                ids.append(match.id)
                i += match.scalars.count
                segmentStart = i
            } else {
                i += 1
            }
        }
        if segmentStart < scalars.count {
            encodeSegment(scalars[segmentStart..<scalars.count], into: &ids)
        }
        return ids
    }

    /// Text for `ids`, as `tokenizers`' decoder does (`▁` → space, `<0xXX>` runs → UTF-8), skipping special tokens.
    public func decode(_ ids: [Int32]) -> String {
        var output = ""
        var pendingBytes: [UInt8] = []
        func flushBytes() {
            guard !pendingBytes.isEmpty else { return }
            output += String(decoding: pendingBytes, as: UTF8.self)
            pendingBytes.removeAll(keepingCapacity: true)
        }
        for id in ids {
            guard id >= 0, Int(id) < idToToken.count, !specialIds.contains(id) else { continue }
            if isByteLevel {
                for scalar in idToToken[Int(id)].unicodeScalars {
                    if let byte = Self.unicodeToByte[scalar] {
                        pendingBytes.append(byte)
                    } else {
                        flushBytes()
                        output.unicodeScalars.append(scalar)
                    }
                }
                continue
            }
            if let byte = byteForTokenId[id] {
                pendingBytes.append(byte)
                continue
            }
            flushBytes()
            output += idToToken[Int(id)].replacingOccurrences(of: "\u{2581}", with: " ")
        }
        flushBytes()
        return output
    }

    // MARK: - Internals

    private static func pairKey(_ left: Int32, _ right: Int32) -> UInt64 {
        (UInt64(UInt32(bitPattern: left)) << 32) | UInt64(UInt32(bitPattern: right))
    }

    private func addedToken(in scalars: [Unicode.Scalar], at index: Int, allowSpecial: Bool) -> AddedToken? {
        guard let candidates = addedByFirstScalar[scalars[index]] else { return nil }
        for token in candidates where allowSpecial || !token.special {
            let length = token.scalars.count
            guard index + length <= scalars.count else { continue }
            var matches = true
            for offset in 1..<max(length, 1) where scalars[index + offset] != token.scalars[offset] {
                matches = false
                break
            }
            if matches { return token }
        }
        return nil
    }

    private func encodeSegment(_ segment: ArraySlice<Unicode.Scalar>, into ids: inout [Int32]) {
        if isByteLevel {
            encodeByteLevelSegment(segment, into: &ids)
            return
        }
        // Normalizer: " " → "▁". Then one symbol per scalar, with byte fallback.
        var symbols: [Int32] = []
        symbols.reserveCapacity(segment.count)
        for scalar in segment {
            let normalized: Unicode.Scalar = scalar == " " ? "\u{2581}" : scalar
            if let id = vocab[Key(String(normalized))] {
                symbols.append(id)
            } else {
                var allBytes = true
                var byteIds: [Int32] = []
                for byte in String(normalized).utf8 {
                    let id = byteTokenIds[Int(byte)]
                    if id < 0 { allBytes = false; break }
                    byteIds.append(id)
                }
                if allBytes {
                    symbols.append(contentsOf: byteIds)
                } else if let unkId {
                    if symbols.last != unkId { symbols.append(unkId) }  // fuse_unk
                }
            }
        }
        ids.append(contentsOf: applyMerges(symbols))
    }

    private func encodeByteLevelSegment(_ segment: ArraySlice<Unicode.Scalar>, into ids: inout [Int32]) {
        let text = String(String.UnicodeScalarView(segment))
        let pattern = #" ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+(?!\S)|\s+"#
        let pieces: [Substring]
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            pieces = matches.compactMap { Range($0.range, in: text).map { text[$0] } }
        } else {
            pieces = [text[...]]
        }

        for piece in pieces where !piece.isEmpty {
            var symbols: [Int32] = []
            symbols.reserveCapacity(piece.utf8.count)
            for byte in piece.utf8 {
                let mapped = String(Self.byteToUnicode[Int(byte)])
                if let id = vocab[Key(mapped)] {
                    symbols.append(id)
                } else if let unkId, symbols.last != unkId {
                    symbols.append(unkId)
                }
            }
            ids.append(contentsOf: applyMerges(symbols))
        }
    }

    private static func detectByteLevel(root: TokenizerJSON.Value) -> Bool {
        func hasByteLevel(_ value: TokenizerJSON.Value?) -> Bool {
            guard let value else { return false }
            if value["type"]?.string == "ByteLevel" { return true }
            if let list = value["pretokenizers"]?.array ?? value["decoders"]?.array {
                return list.contains { hasByteLevel($0) }
            }
            return false
        }
        return hasByteLevel(root["pre_tokenizer"]) || hasByteLevel(root["decoder"])
    }

    private static func makeByteToUnicode() -> [Unicode.Scalar] {
        var bs = Array(33...126) + Array(161...172) + Array(174...255)
        var cs = bs
        var n = 0
        for b in 0..<256 where !bs.contains(b) {
            bs.append(b)
            cs.append(256 + n)
            n += 1
        }
        var table = [Unicode.Scalar](repeating: " ", count: 256)
        for (b, c) in zip(bs, cs) {
            table[b] = Unicode.Scalar(c)!
        }
        return table
    }

    /// Lowest-rank-first merging with a heap, ties to the leftmost pair (as `tokenizers`' `Word::merge_all`).
    private func applyMerges(_ initial: [Int32]) -> [Int32] {
        let count = initial.count
        guard count > 1 else { return initial }
        var symbol = initial
        var prev = [Int](repeating: -1, count: count)
        var next = [Int](repeating: -1, count: count)
        var alive = [Bool](repeating: true, count: count)
        for i in 0..<count {
            prev[i] = i - 1
            next[i] = i + 1 < count ? i + 1 : -1
        }

        var heap = MinHeap()
        func push(_ position: Int) {
            let right = next[position]
            guard right >= 0, let merge = merges[Self.pairKey(symbol[position], symbol[right])] else { return }
            heap.push((UInt64(UInt32(merge.rank)) << 32) | UInt64(UInt32(position)))
        }
        for i in 0..<(count - 1) { push(i) }

        while let top = heap.pop() {
            let rank = Int32(truncatingIfNeeded: top >> 32)
            let position = Int(UInt32(truncatingIfNeeded: top))
            guard alive[position] else { continue }
            let right = next[position]
            guard right >= 0,
                  let merge = merges[Self.pairKey(symbol[position], symbol[right])],
                  merge.rank == rank
            else { continue }

            symbol[position] = merge.id
            alive[right] = false
            let afterRight = next[right]
            next[position] = afterRight
            if afterRight >= 0 { prev[afterRight] = position }

            if prev[position] >= 0 { push(prev[position]) }
            push(position)
        }

        var result: [Int32] = []
        result.reserveCapacity(count)
        var i = 0
        while i >= 0 {
            result.append(symbol[i])
            i = next[i]
        }
        return result
    }
}

/// A binary min-heap of packed (rank, position) keys.
private struct MinHeap {
    private var items: [UInt64] = []

    mutating func push(_ value: UInt64) {
        items.append(value)
        var child = items.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard items[child] < items[parent] else { break }
            items.swapAt(child, parent)
            child = parent
        }
    }

    mutating func pop() -> UInt64? {
        guard let first = items.first else { return nil }
        let last = items.removeLast()
        if !items.isEmpty {
            items[0] = last
            var parent = 0
            while true {
                let left = 2 * parent + 1
                let right = left + 1
                var smallest = parent
                if left < items.count, items[left] < items[smallest] { smallest = left }
                if right < items.count, items[right] < items[smallest] { smallest = right }
                if smallest == parent { break }
                items.swapAt(parent, smallest)
                parent = smallest
            }
        }
        return first
    }
}

/// A minimal JSON reader for tokenizer.json that keeps every string exactly as written (objects stay ordered lists
/// of pairs, so no key is merged with another).
enum TokenizerJSON {
    indirect enum Value {
        case string(String)
        case number(Double)
        case bool(Bool)
        case null
        case array([Value])
        case object([(String, Value)])

        subscript(key: String) -> Value? {
            guard case .object(let pairs) = self else { return nil }
            let wanted = Array(key.utf8)
            return pairs.first { Array($0.0.utf8) == wanted }?.1
        }

        var string: String? { if case .string(let value) = self { return value } else { return nil } }
        var number: Double? { if case .number(let value) = self { return value } else { return nil } }
        var bool: Bool? { if case .bool(let value) = self { return value } else { return nil } }
        var array: [Value]? { if case .array(let value) = self { return value } else { return nil } }
    }

    struct ParseError: Error, LocalizedError {
        let offset: Int
        var errorDescription: String? { "tokenizer.json isn't valid JSON (at byte \(offset))." }
    }

    static func parse(_ data: Data) throws -> Value {
        try data.withUnsafeBytes { raw in
            var parser = Parser(bytes: raw.bindMemory(to: UInt8.self))
            let value = try parser.parseValue()
            parser.skipWhitespace()
            guard parser.index == parser.bytes.count else { throw ParseError(offset: parser.index) }
            return value
        }
    }

    private struct Parser {
        let bytes: UnsafeBufferPointer<UInt8>
        var index = 0

        mutating func skipWhitespace() {
            while index < bytes.count {
                switch bytes[index] {
                case 0x20, 0x0A, 0x0D, 0x09: index += 1
                default: return
                }
            }
        }

        mutating func expect(_ byte: UInt8) throws {
            skipWhitespace()
            guard index < bytes.count, bytes[index] == byte else { throw ParseError(offset: index) }
            index += 1
        }

        mutating func parseValue() throws -> Value {
            skipWhitespace()
            guard index < bytes.count else { throw ParseError(offset: index) }
            switch bytes[index] {
            case UInt8(ascii: "{"):
                index += 1
                var pairs: [(String, Value)] = []
                skipWhitespace()
                if index < bytes.count, bytes[index] == UInt8(ascii: "}") { index += 1; return .object(pairs) }
                while true {
                    skipWhitespace()
                    let key = try parseString()
                    try expect(UInt8(ascii: ":"))
                    pairs.append((key, try parseValue()))
                    skipWhitespace()
                    guard index < bytes.count else { throw ParseError(offset: index) }
                    if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                    if bytes[index] == UInt8(ascii: "}") { index += 1; return .object(pairs) }
                    throw ParseError(offset: index)
                }
            case UInt8(ascii: "["):
                index += 1
                var items: [Value] = []
                skipWhitespace()
                if index < bytes.count, bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                while true {
                    items.append(try parseValue())
                    skipWhitespace()
                    guard index < bytes.count else { throw ParseError(offset: index) }
                    if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                    if bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                    throw ParseError(offset: index)
                }
            case UInt8(ascii: "\""):
                return .string(try parseString())
            case UInt8(ascii: "t"):
                try literal("true"); return .bool(true)
            case UInt8(ascii: "f"):
                try literal("false"); return .bool(false)
            case UInt8(ascii: "n"):
                try literal("null"); return .null
            default:
                return .number(try parseNumber())
            }
        }

        mutating func literal(_ word: StaticString) throws {
            let count = word.utf8CodeUnitCount
            guard index + count <= bytes.count else { throw ParseError(offset: index) }
            for offset in 0..<count where bytes[index + offset] != word.utf8Start[offset] {
                throw ParseError(offset: index)
            }
            index += count
        }

        mutating func parseNumber() throws -> Double {
            let start = index
            while index < bytes.count, Self.isNumberByte(bytes[index]) { index += 1 }
            guard index > start,
                  let value = Double(String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<index]), as: UTF8.self))
            else { throw ParseError(offset: start) }
            return value
        }

        static func isNumberByte(_ byte: UInt8) -> Bool {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "+"), UInt8(ascii: "."),
                 UInt8(ascii: "e"), UInt8(ascii: "E"):
                return true
            default:
                return false
            }
        }

        mutating func parseString() throws -> String {
            guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw ParseError(offset: index) }
            index += 1
            let start = index
            // Fast path: no escapes.
            while index < bytes.count, bytes[index] != UInt8(ascii: "\""), bytes[index] != UInt8(ascii: "\\") {
                index += 1
            }
            guard index < bytes.count else { throw ParseError(offset: start) }
            if bytes[index] == UInt8(ascii: "\"") {
                let text = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<index]), as: UTF8.self)
                index += 1
                return text
            }
            var out = Array(UnsafeBufferPointer(rebasing: bytes[start..<index]))
            while index < bytes.count {
                let byte = bytes[index]
                if byte == UInt8(ascii: "\"") {
                    index += 1
                    return String(decoding: out, as: UTF8.self)
                }
                if byte != UInt8(ascii: "\\") {
                    out.append(byte)
                    index += 1
                    continue
                }
                index += 1
                guard index < bytes.count else { break }
                let escape = bytes[index]
                index += 1
                switch escape {
                case UInt8(ascii: "\""): out.append(0x22)
                case UInt8(ascii: "\\"): out.append(0x5C)
                case UInt8(ascii: "/"): out.append(0x2F)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "u"):
                    var code = try hex4()
                    if (0xD800...0xDBFF).contains(code), index + 1 < bytes.count,
                       bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") {
                        let save = index
                        index += 2
                        let low = try hex4()
                        if (0xDC00...0xDFFF).contains(low) {
                            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                        } else {
                            index = save
                        }
                    }
                    let scalar = Unicode.Scalar(code) ?? "\u{FFFD}"
                    out.append(contentsOf: Array(String(Character(scalar)).utf8))
                default:
                    throw ParseError(offset: index - 1)
                }
            }
            throw ParseError(offset: start)
        }

        mutating func hex4() throws -> UInt32 {
            guard index + 4 <= bytes.count else { throw ParseError(offset: index) }
            var value: UInt32 = 0
            for _ in 0..<4 {
                let byte = bytes[index]
                let digit: UInt32
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt32(byte - UInt8(ascii: "0"))
                case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt32(byte - UInt8(ascii: "a") + 10)
                case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt32(byte - UInt8(ascii: "A") + 10)
                default: throw ParseError(offset: index)
                }
                value = value << 4 | digit
                index += 1
            }
            return value
        }
    }
}
