import Testing

@testable import LSSCore

@Suite("ASR-08: LocalAgreement-2")
struct LocalAgreementTests {
    func words(_ s: String, from t: Double = 0) -> [TimedWord] {
        s.split(separator: " ").enumerated().map { i, w in
            TimedWord(String(w), start: t + Double(i) * 0.3, end: t + Double(i) * 0.3 + 0.25)
        }
    }

    @Test("Commits only what two hypotheses agree on")
    func agreement() {
        var la = LocalAgreement()
        #expect(la.process(hypothesis: words("hej på"), audioNow: 1).isEmpty)
        let c = la.process(hypothesis: words("hej på dig"), audioNow: 1.2)
        #expect(c.map(\.text) == ["hej", "på"])
        #expect(la.pending.map(\.text) == ["dig"])
    }

    @Test("Rewrites of uncommitted words never duplicate or lose committed words")
    func revisions() {
        var la = LocalAgreement()
        _ = la.process(hypothesis: words("det var en"), audioNow: 1)
        _ = la.process(hypothesis: words("det var en gång"), audioNow: 1.2)
        _ = la.process(hypothesis: words("det var en gång en"), audioNow: 1.4)
        _ = la.process(hypothesis: words("det var en gång en katt"), audioNow: 1.6)
        _ = la.process(hypothesis: words("det var en gång en katt."), audioNow: 1.8, isLast: true)
        #expect(la.committed.map(\.text) == ["det", "var", "en", "gång", "en", "katt."])
    }

    @Test("Window trims at a sentence end once it exceeds the max window")
    func trim() {
        var la = LocalAgreement(maxWindow: 4)
        _ = la.process(hypothesis: words("one two. three four"), audioNow: 4.5)
        _ = la.process(hypothesis: words("one two. three four five"), audioNow: 4.7)
        #expect(la.bufferStart > 0)
        #expect(la.prompt.hasPrefix("one two."))
    }

    @Test("difflib-compatible matching blocks")
    func blocks() {
        let b = LocalAgreement.matchingBlocks(["a", "b", "c", "d"], ["x", "b", "c", "y", "d"])
        #expect(b == [.init(a: 1, b: 1, size: 2), .init(a: 3, b: 4, size: 1)])
    }
}
