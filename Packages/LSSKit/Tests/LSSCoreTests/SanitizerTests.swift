import Testing

@testable import LSSCore

@Suite("VAD-02: text sanitizer")
struct SanitizerTests {
    let s = TextSanitizer()

    @Test("Special tokens are removed")
    func specialTokens() {
        #expect(s.cleanWords(["<|nospeech|>", "Hej", "[BLANK_AUDIO]", "på<|sv|>", "dig"]) == ["Hej", "på", "dig"])
        #expect(s.cleanWord("...") == nil)
        #expect(s.cleanWord("♪♪") == nil)
    }

    @Test("Known hallucinated phrases are removed, normal speech kept")
    func phrases() {
        let words = "Textning Stina Hedin www.btistudios.com".split(separator: " ").map(String.init)
        #expect(s.removeBlockedPhrases(words).count < words.count)
        let normal = "Thank you for coming today".split(separator: " ").map(String.init)
        #expect(s.removeBlockedPhrases(normal) == normal)
        let watching = "Thanks for watching!".split(separator: " ").map(String.init)
        #expect(s.removeBlockedPhrases(watching).isEmpty)
    }

    @Test("Repetition loops collapse, ordinary repeats stay")
    func loops() {
        #expect(s.collapseRepeats(["the", "the", "the", "the", "end"]) == ["the", "end"])
        #expect(
            s.collapseRepeats("I mean I mean I mean so".split(separator: " ").map(String.init)) == ["I", "mean", "so"])
        #expect(s.collapseRepeats(["very", "very", "good"]) == ["very", "very", "good"])
    }

    @Test("MT-07: empty or punctuation-only text is not translatable")
    func translatable() {
        #expect(!"".hasTranslatableContent)
        #expect(!" ... ".hasTranslatableContent)
        #expect("Sim.".hasTranslatableContent)
    }
}
