import Testing

@testable import LSSCore

@Suite("ASR-09: windowed commit (v0.5)")
struct WindowCommitterTests {
    func w(_ t: String, _ s: Double, _ e: Double) -> TimedWord { TimedWord(t, start: s, end: e) }

    @Test("Commits only words with ≥ 1 s of audio after them")
    func rightContext() {
        var c = WindowCommitter(rightContext: 1)
        let r = c.process([w("a", 0.1, 0.4), w("b", 2.5, 2.8), w("c", 3.3, 3.8)], windowEnd: 4)
        #expect(r.committed.map(\.text) == ["a", "b"])
        #expect(r.tentative.map(\.text) == ["c"])
        #expect(c.commitFrom == 3)
    }

    @Test("The next window continues without repeating committed words")
    func continues() {
        var c = WindowCommitter(rightContext: 1)
        _ = c.process([w("a", 0.1, 0.4), w("b", 2.5, 2.8)], windowEnd: 4)
        let r = c.process([w("a", 0.1, 0.4), w("b", 2.5, 2.8), w("c", 3.3, 3.8), w("d", 4.5, 4.9)], windowEnd: 5)
        #expect(r.committed.map(\.text) == ["c"])
        #expect(r.tentative.map(\.text) == ["d"])
    }

    @Test("Seam guard drops a word re-emitted with shifted times")
    func seam() {
        var c = WindowCommitter(rightContext: 1)
        _ = c.process([w("casa,", 2.7, 2.98)], windowEnd: 4)
        let r = c.process([w("casa", 2.95, 3.2), w("nova", 3.3, 3.6)], windowEnd: 5)
        #expect(r.committed.map(\.text) == ["nova"])
    }

    @Test("End of stream commits everything left")
    func last() {
        var c = WindowCommitter(rightContext: 1)
        _ = c.process([w("a", 0.1, 0.4)], windowEnd: 2)
        let r = c.process([w("b", 1.5, 1.9), w("c", 2.2, 2.4)], windowEnd: 2.5, isLast: true)
        #expect(r.committed.map(\.text) == ["b", "c"])
    }

    @Test("Seam guard also drops variants of the same word from an overlapping window")
    func seamVariants() {
        var c = WindowCommitter(rightContext: 1, seamTolerance: 0.3)
        _ = c.process([w("krympning", 2.5, 2.9), w("sju", 3.0, 3.2)], windowEnd: 4.2)
        let r = c.process([w("krympningar", 3.1, 3.5), w("7", 3.15, 3.3), w("grindar", 3.6, 3.9)], windowEnd: 5)
        #expect(r.committed.map(\.text) == ["grindar"])
    }

    @Test("A real repeated word later in time is kept")
    func realRepeat() {
        var c = WindowCommitter(rightContext: 1, seamTolerance: 0.16)
        let r = c.process([w("muito", 0.2, 0.5), w("muito", 1.5, 1.8)], windowEnd: 3)
        #expect(r.committed.map(\.text) == ["muito", "muito"])
    }
}
