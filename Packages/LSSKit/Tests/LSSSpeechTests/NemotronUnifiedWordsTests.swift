import Testing

@testable import LSSSpeech

@Suite("ASR-10: Nemotron Unified word times")
struct NemotronUnifiedWordsTests {
    @Test("Pieces join into words; late punctuation does not move the end time")
    func punctuation() {
        let w = NemotronUnifiedDecoder.words(
            [("▁Organ", 10), ("ização", 12), ("▁Social", 20), ("▁.", 45)], start: 100, frameSeconds: 0.08)
        #expect(w.map(\.text) == ["Organização", "Social."])
        #expect(abs(w[1].start - 101.6) < 1e-9)
        #expect(abs(w[1].end - 101.68) < 1e-9)  // frame 20 + 1, not the "." at frame 45
    }
}
