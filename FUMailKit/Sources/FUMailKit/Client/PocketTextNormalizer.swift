import Foundation

/// Normalizes numbers, times, currency, URLs, emails, custom phonetic spellings, and punctuation
/// before Kyutai Pocket TTS (`pocket_tokenizer.json`) tokenization, since Pocket's Unigram tokenizer
/// has no built-in text normalizer.
public enum PocketTextNormalizer {
    private static let enAULocale = Locale(identifier: "en_AU")

    private static func makeSpellOutFormatter() -> NumberFormatter {
        let formatter = NumberFormatter()
        formatter.numberStyle = .spellOut
        formatter.locale = enAULocale
        return formatter
    }

    /// Normalizes full text for Pocket TTS before sentence chunking and tokenization.
    public static func normalize(
        _ text: String,
        phonetics: [(word: String, phonetic: String)] = []
    ) -> String {
        var result = text
        result = replaceURLs(in: result)
        result = replaceEmails(in: result)
        result = replacePhonetics(in: result, phonetics: phonetics)
        result = replaceTimes(in: result)
        result = replaceCurrency(in: result)
        result = replacePercentages(in: result)
        result = replaceOrdinals(in: result)
        result = replaceDecimals(in: result)
        result = replaceYears(in: result)
        result = replaceIntegers(in: result)
        result = cleanWhitespaceAndSemicolons(result)
        return result
    }

    /// Applies per-chunk prompt hygiene (punctuation, capitalization, spacing) right before tokenization.
    public static func cleanChunk(_ chunk: String) -> String {
        var cleaned = cleanWhitespaceAndSemicolons(chunk)
        guard !cleaned.isEmpty else { return "" }

        if let first = cleaned.first, first.isLowercase {
            cleaned = first.uppercased() + cleaned.dropFirst()
        }

        if let last = cleaned.last, !".!?…".contains(last) {
            cleaned.append(".")
        }
        return cleaned
    }

    // MARK: - Passes

    private static func replaceURLs(in text: String) -> String {
        replacingMatches(pattern: #"https?://[^\s<>()]+"#, in: text) { match in
            var raw = match
            var trailing = ""
            while let last = raw.last, ".,);:!?".contains(last) {
                trailing.insert(last, at: trailing.startIndex)
                raw.removeLast()
            }
            if let host = URL(string: raw)?.host, !host.isEmpty {
                let stripped = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
                let spokenHost = stripped.replacingOccurrences(of: ".", with: " dot ")
                return spokenHost + trailing
            }
            return "link" + trailing
        }
    }

    private static func replaceEmails(in text: String) -> String {
        replacingMatches(pattern: #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#, in: text) { email in
            let parts = email.split(separator: "@", maxSplits: 1)
            guard parts.count == 2 else { return email }
            let local = parts[0].replacingOccurrences(of: ".", with: " dot ")
            let domain = parts[1].replacingOccurrences(of: ".", with: " dot ")
            return "\(local) at \(domain)"
        }
    }

    private static func replacePhonetics(
        in text: String,
        phonetics: [(word: String, phonetic: String)]
    ) -> String {
        guard !phonetics.isEmpty else { return text }
        var result = text
        for (word, phonetic) in phonetics {
            let trimmedWord = word.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedPhonetic = phonetic.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedWord.isEmpty, !trimmedPhonetic.isEmpty else { continue }
            let pattern = "\\b\(NSRegularExpression.escapedPattern(for: trimmedWord))\\b"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(location: 0, length: (result as NSString).length)
            result = regex.stringByReplacingMatches(
                in: result,
                range: range,
                withTemplate: NSRegularExpression.escapedTemplate(for: trimmedPhonetic)
            )
        }
        return result
    }

    private static func replaceTimes(in text: String) -> String {
        let formatter = makeSpellOutFormatter()
        // 1. Expand time ranges like "14:00–15:00" or "9:00am-5:00pm" before normalizing each endpoint.
        var result = replacingMatches(
            pattern: #"\b(\d{1,2}:\d{2}(?:\s*(?:am|pm|a\.m\.|p\.m\.))?)\s*[–-]\s*(\d{1,2}:\d{2}(?:\s*(?:am|pm|a\.m\.|p\.m\.))?)"#,
            in: text
        ) { match in
            let parts = match.components(separatedBy: CharacterSet(charactersIn: "–-"))
            guard parts.count == 2 else { return match }
            return "\(parts[0].trimmingCharacters(in: .whitespaces)) to \(parts[1].trimmingCharacters(in: .whitespaces))"
        }

        // 2. Full HH:MM [am/pm] times.
        let pattern = #"\b(\d{1,2}):(\d{2})(?:\s*(?:(am|pm)\b|(a\.m\.|p\.m\.)))?"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let ns = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                let mutable = NSMutableString(string: result)
                for match in matches.reversed() {
                    let hourStr = ns.substring(with: match.range(at: 1))
                    let minStr = ns.substring(with: match.range(at: 2))
                    guard let hour = Int(hourStr), let minute = Int(minStr),
                          (0...23).contains(hour), (0...59).contains(minute)
                    else { continue }

                    let suffixRange = match.range(at: 3).location != NSNotFound ? match.range(at: 3) : match.range(at: 4)
                    var period: String?
                    if suffixRange.location != NSNotFound {
                        let raw = ns.substring(with: suffixRange).lowercased().replacingOccurrences(of: ".", with: "")
                        period = raw == "am" ? "AM" : "PM"
                    }

                    var displayHour = hour
                    if period == nil && hour >= 13 {
                        displayHour = hour - 12
                        period = "PM"
                    } else if period == nil && hour == 0 && minute == 0 {
                        mutable.replaceCharacters(in: match.range, with: "midnight")
                        continue
                    } else if period == nil && hour == 0 {
                        displayHour = 12
                        period = "AM"
                    }

                    let spokenHour = spellOut(displayHour, formatter: formatter)
                    var parts = [spokenHour]
                    if minute == 0 {
                        if period == nil {
                            parts.append("o'clock")
                        }
                    } else if minute < 10 {
                        parts.append("oh")
                        parts.append(spellOut(minute, formatter: formatter))
                    } else {
                        parts.append(spellOut(minute, formatter: formatter))
                    }
                    if let period {
                        parts.append(period)
                    }
                    mutable.replaceCharacters(in: match.range, with: parts.joined(separator: " "))
                }
                result = mutable as String
            }
        }

        // 3. Hour-only times like "2pm" or "9 a.m."
        let hourOnlyPattern = #"\b(\d{1,2})\s*(?:(am|pm)\b|(a\.m\.|p\.m\.))"#
        if let regex = try? NSRegularExpression(pattern: hourOnlyPattern, options: [.caseInsensitive]) {
            let ns = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                let mutable = NSMutableString(string: result)
                for match in matches.reversed() {
                    guard let hour = Int(ns.substring(with: match.range(at: 1))), (1...12).contains(hour) else { continue }
                    let suffixRange = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 3)
                    guard suffixRange.location != NSNotFound else { continue }
                    let raw = ns.substring(with: suffixRange).lowercased().replacingOccurrences(of: ".", with: "")
                    let period = raw == "am" ? "AM" : "PM"
                    mutable.replaceCharacters(in: match.range, with: "\(spellOut(hour, formatter: formatter)) \(period)")
                }
                result = mutable as String
            }
        }
        return result
    }

    private static func replaceCurrency(in text: String) -> String {
        let pattern = #"\$(\d+(?:,\d{3})*)(?:\.(\d{1,2}))?\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let formatter = makeSpellOutFormatter()
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let rawDollars = ns.substring(with: match.range(at: 1)).replacingOccurrences(of: ",", with: "")
            guard let dollars = Int(rawDollars) else { continue }
            let dollarWord = dollars == 1 ? "dollar" : "dollars"
            var spoken = "\(spellOut(dollars, formatter: formatter)) \(dollarWord)"

            let centsRange = match.range(at: 2)
            if centsRange.location != NSNotFound {
                let rawCents = ns.substring(with: centsRange)
                let normalizedCents = rawCents.count == 1 ? (Int(rawCents) ?? 0) * 10 : (Int(rawCents) ?? 0)
                if normalizedCents > 0 {
                    let centWord = normalizedCents == 1 ? "cent" : "cents"
                    spoken += " and \(spellOut(normalizedCents, formatter: formatter)) \(centWord)"
                }
            }
            mutable.replaceCharacters(in: match.range, with: spoken)
        }
        return mutable as String
    }

    private static func replacePercentages(in text: String) -> String {
        let pattern = #"(\d+(?:\.\d+)?)%"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let formatter = makeSpellOutFormatter()
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let numStr = ns.substring(with: match.range(at: 1))
            let spoken: String
            if numStr.contains(".") {
                spoken = spellDecimalString(numStr, formatter: formatter)
            } else if let value = Int(numStr) {
                spoken = spellOut(value, formatter: formatter)
            } else {
                continue
            }
            mutable.replaceCharacters(in: match.range, with: "\(spoken) percent")
        }
        return mutable as String
    }

    private static func replaceOrdinals(in text: String) -> String {
        let pattern = #"\b(\d+)(?:st|nd|rd|th)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        let formatter = makeSpellOutFormatter()
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let numStr = ns.substring(with: match.range(at: 1))
            guard let value = Int(numStr) else { continue }
            let cardinal = spellOut(value, formatter: formatter)
            mutable.replaceCharacters(in: match.range, with: ordinalize(cardinal))
        }
        return mutable as String
    }

    private static func replaceDecimals(in text: String) -> String {
        let pattern = #"\b(\d+)\.(\d+)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let formatter = makeSpellOutFormatter()
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let raw = ns.substring(with: match.range)
            mutable.replaceCharacters(in: match.range, with: spellDecimalString(raw, formatter: formatter))
        }
        return mutable as String
    }

    private static func replaceYears(in text: String) -> String {
        let pattern = #"\b(19\d{2}|20\d{2})\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let formatter = makeSpellOutFormatter()
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            guard let year = Int(ns.substring(with: match.range)) else { continue }
            let spoken = spellYear(year, formatter: formatter)
            mutable.replaceCharacters(in: match.range, with: spoken)
        }
        return mutable as String
    }

    private static func replaceIntegers(in text: String) -> String {
        let pattern = #"\b\d+(?:,\d{3})*\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let formatter = makeSpellOutFormatter()
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let raw = ns.substring(with: match.range).replacingOccurrences(of: ",", with: "")
            guard let value = Int(raw) else { continue }
            mutable.replaceCharacters(in: match.range, with: spellOut(value, formatter: formatter))
        }
        return mutable as String
    }

    private static func cleanWhitespaceAndSemicolons(_ text: String) -> String {
        text
            .replacingOccurrences(of: ";", with: ",")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Helpers

    private static func replacingMatches(
        pattern: String,
        in text: String,
        transform: (String) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let matched = ns.substring(with: match.range)
            mutable.replaceCharacters(in: match.range, with: transform(matched))
        }
        return mutable as String
    }

    private static func spellOut(_ number: Int, formatter: NumberFormatter) -> String {
        formatter.string(from: NSNumber(value: number)) ?? String(number)
    }

    private static func spellDecimalString(_ raw: String, formatter: NumberFormatter) -> String {
        let parts = raw.split(separator: ".", maxSplits: 1)
        guard parts.count == 2, let whole = Int(parts[0]) else { return raw }
        let wholeSpoken = spellOut(whole, formatter: formatter)
        let fracDigits = parts[1].compactMap { Int(String($0)) }.map { spellOut($0, formatter: formatter) }
        return "\(wholeSpoken) point \(fracDigits.joined(separator: " "))"
    }

    private static func spellYear(_ year: Int, formatter: NumberFormatter) -> String {
        if year == 2000 { return "two thousand" }
        if (2001...2009).contains(year) {
            return "two thousand and \(spellOut(year - 2000, formatter: formatter))"
        }
        let century = year / 100
        let remainder = year % 100
        let centurySpoken = spellOut(century, formatter: formatter)
        if remainder == 0 {
            return "\(centurySpoken) hundred"
        }
        if remainder < 10 {
            return "\(centurySpoken) oh \(spellOut(remainder, formatter: formatter))"
        }
        return "\(centurySpoken) \(spellOut(remainder, formatter: formatter))"
    }

    private static func ordinalize(_ cardinal: String) -> String {
        let irregulars: [String: String] = [
            "one": "first",
            "two": "second",
            "three": "third",
            "five": "fifth",
            "eight": "eighth",
            "nine": "ninth",
            "twelve": "twelfth",
        ]

        // Handle hyphenated compounds like "twenty-one" -> "twenty-first".
        if let hyphen = cardinal.lastIndex(of: "-") {
            let prefix = cardinal[...hyphen]
            let tail = String(cardinal[cardinal.index(after: hyphen)...])
            return String(prefix) + ordinalizeWord(tail, irregulars: irregulars)
        }
        if let space = cardinal.lastIndex(of: " ") {
            let prefix = cardinal[...space]
            let tail = String(cardinal[cardinal.index(after: space)...])
            return String(prefix) + ordinalizeWord(tail, irregulars: irregulars)
        }
        return ordinalizeWord(cardinal, irregulars: irregulars)
    }

    private static func ordinalizeWord(_ word: String, irregulars: [String: String]) -> String {
        if let irregular = irregulars[word] { return irregular }
        if word.hasSuffix("y") { return String(word.dropLast()) + "ieth" }
        return word + "th"
    }
}
