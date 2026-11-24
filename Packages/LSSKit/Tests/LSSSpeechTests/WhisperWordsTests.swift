import Testing

@testable import LSSSpeech

@Suite("ASR-11: Whisper token → word times")
struct WhisperWordsTests {
    @Test("BPE pieces join, punctuation attaches, times stay monotonic")
    func words() {
        let w = WhisperDecoder.words([
            (" Rör", 21.0, 19.49), (" ih", 21.0, 20.0), ("op", 20.0, 20.15), (",", 20.2, 20.3), (" de", 20.3, 20.5),
        ])
        #expect(w.map(\.text) == ["Rör", "ihop,", "de"])
        for x in w { #expect(x.end >= x.start) }
        #expect(zip(w, w.dropFirst()).allSatisfy { $0.end <= $1.start })
    }
}
