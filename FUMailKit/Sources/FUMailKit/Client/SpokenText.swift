import Foundation

/// How Siri says words it gets wrong in a Siri or Shortcuts answer (`QuickLook.readOut`): each word is replaced by
/// a respelling Siri reads right ("Traceforce" → "Trace force"). Only what Siri says changes; the list under Siri's
/// reply and a shortcut's output keep the real spelling. (Siri's spoken reply is plain text, so no IPA.)
public enum SpokenText {
    /// Word → how Siri should say it. Matched as whole words, ignoring case. Manage with
    /// `make say WORD=… AS="…"`.
    public static let sounds: [String: String] = [
        "ignivo": "ig nee voh",
        "neoine": "nee oh ine",
    ]

    /// `text` with every word in `sounds` replaced by its respelling.
    public static func spoken(from text: String, sounds: [String: String] = SpokenText.sounds) -> String {
        var result = text
        for (word, sound) in sounds {
            let pattern = "\\b\(NSRegularExpression.escapedPattern(for: word))\\b"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: NSRegularExpression.escapedTemplate(for: sound)
            )
        }
        return result
    }
}
