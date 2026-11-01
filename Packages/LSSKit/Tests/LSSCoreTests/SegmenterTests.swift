import Testing

@testable import LSSCore

@Suite("SEG: clause segmentation")
struct SegmenterTests {
    @Test("SEG-01: closes at punctuation")
    func punctuation() {
        var s = ClauseSegmenter()
        let closed = s.append("Hello there, how are you? I am".split(separator: " ").map(String.init))
        #expect(closed.map(\.text) == ["Hello there,", "how are you?"])
        #expect(s.openTail == ["I", "am"])
    }

    @Test("SEG-01: closes after 8 words without punctuation (fast talker)")
    func wordCap() {
        var s = ClauseSegmenter(maxWords: 8)
        let words = (1...19).map { "w\($0)" }
        let closed = s.append(words)
        #expect(closed.count == 2)
        #expect(closed[0].words == 0..<8)
        #expect(closed[1].words == 8..<16)
        #expect(s.openTail.count == 3)
    }

    @Test("SEG-01: end of utterance closes the open tail")
    func endOfUtterance() {
        var s = ClauseSegmenter()
        _ = s.append(["so", "we", "went"])
        let closed = s.append([], endOfUtterance: true)
        #expect(closed.map(\.text) == ["so we went"])
        #expect(s.openTail.isEmpty)
        #expect(s.append([], endOfUtterance: true).isEmpty)
    }

    @Test("Words arriving one at a time give the same clauses as a batch")
    func incremental() {
        let text = "One, two three four five six seven eight nine ten. Eleven"
        var batch = ClauseSegmenter()
        let b = batch.append(text.split(separator: " ").map(String.init))
        var inc = ClauseSegmenter()
        var i: [Clause] = []
        for w in text.split(separator: " ") { i += inc.append([String(w)]) }
        #expect(b == i)
    }

    @Test("LAT-05: the draft covers clauses still waiting for commit plus the tail, capped")
    func draftStart() {
        var s = ClauseSegmenter()
        _ = s.append("a b, c d, e f".split(separator: " ").map(String.init))
        // clauses: [a b,] [c d,]; tail: e f
        #expect(s.draftStart(firstPendingClause: nil, cap: 16) == 4)
        #expect(s.draftStart(firstPendingClause: 1, cap: 16) == 2)
        #expect(s.draftStart(firstPendingClause: 0, cap: 3) == 3)
        #expect(s.clauseIndex(ofWord: 2) == 1)
        #expect(s.clauseIndex(ofWord: 5) == 2)
    }
}

@Suite("MODE")
struct ModeTests {
    @Test("MODE-04: same language means transcribe-only")
    func sameLanguage() {
        #expect(CaptionMode.resolve(source: .portugueseBR, target: .portuguesePT) == .transcribe)
        #expect(CaptionMode.resolve(source: .english, target: nil) == .transcribe)
        #expect(CaptionMode.resolve(source: .english, target: .portuguesePT) == .translate(to: .portuguesePT))
    }
}
