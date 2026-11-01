import Foundation

/// Removes what speech engines invent or leak (VAD-02): special tokens, known credit and
/// "thank you" hallucinations, and repetition loops. Pure, so it is cheap to run on every word.
public struct TextSanitizer: Sendable {
    /// Whole-utterance phrases that Whisper-family models invent on silence or music
    /// (bench: "Thank you.", "Textning Stina Hedin www.btistudios.com").
    public var blockedPhrases: [String] = [
        "textning stina hedin", "btistudios", "svensktextning", "undertexter från amara",
        "thanks for watching", "thank you for watching", "subtitles by the amara",
        "like and subscribe", "legendas pela comunidade amara", "obrigado por assistir",
        "tack för att ni tittade", "tack för att du tittade",
    ]
    /// Repeats of the same word or 2–4 word phrase at or above this count are cut back to one.
    public var maxRepeats = 3

    public init() {}

    private static let special = try! NSRegularExpression(
        pattern: #"<\|[^|]*\|>|\[_[A-Z]+_\]|\[BLANK_AUDIO\]|\[MUSIC\]|\(music\)|♪+"#,
        options: [.caseInsensitive])

    /// Cleans one word. Returns nil when nothing displayable is left.
    public func cleanWord(_ word: String) -> String? {
        let range = NSRange(word.startIndex..., in: word)
        var w = Self.special.stringByReplacingMatches(in: word, range: range, withTemplate: "")
        w = w.replacingOccurrences(of: "<|", with: "").replacingOccurrences(of: "|>", with: "")
        w = w.trimmingCharacters(in: .whitespacesAndNewlines)
        if w.isEmpty || w.lowercased().contains("nospeech") { return nil }
        // Lone clause punctuation from a streaming engine is kept: it closes clauses (SEG-01).
        if w.count == 1, ".,?!;:".contains(w) { return w }
        if w.unicodeScalars.allSatisfy({
            CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0)
        }) {
            return nil
        }
        return w
    }

    public func cleanWords(_ words: [String]) -> [String] {
        collapseRepeats(words.compactMap(cleanWord))
    }

    /// True when the text is one of the known hallucinated phrases.
    public func isBlockedPhrase(_ words: [String]) -> Bool {
        let text = normalized(words.joined(separator: " "))
        guard !text.isEmpty else { return false }
        return blockedPhrases.contains { text.contains($0) }
    }

    /// Words with phrase hallucinations removed (a trailing window of up to 8 words is checked).
    public func removeBlockedPhrases(_ words: [String]) -> [String] {
        var out = words
        for phrase in blockedPhrases {
            let pw = phrase.split(separator: " ").map(String.init)
            var i = 0
            while i + pw.count <= out.count {
                let window = out[i..<(i + pw.count)].map(normalized)
                if window.joined(separator: " ").contains(phrase) {
                    out.removeSubrange(i..<(i + pw.count))
                } else {
                    i += 1
                }
            }
        }
        return out
    }

    /// Cuts loops like "the the the the" or "I mean I mean I mean" down to one occurrence.
    public func collapseRepeats(_ words: [String]) -> [String] {
        var out = words
        for n in 1...4 {
            var i = 0
            while i + n <= out.count {
                let unit = out[i..<(i + n)].map(normalized)
                var k = 1
                while i + (k + 1) * n <= out.count, out[(i + k * n)..<(i + (k + 1) * n)].map(normalized) == unit {
                    k += 1
                }
                if k >= maxRepeats && !unit.joined().isEmpty {
                    out.removeSubrange((i + n)..<(i + k * n))
                }
                i += 1
            }
        }
        return out
    }

    public func normalized(_ s: String) -> String {
        s.lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "." }
            .map(String.init).joined()
            .trimmingCharacters(in: .whitespaces)
    }
}

extension String {
    /// True when the text has at least one letter or digit (MT-07: never translate empty text).
    public var hasTranslatableContent: Bool {
        unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }
}
