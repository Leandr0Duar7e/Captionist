import Testing

@testable import LSSCore

@Suite("SEG-10: unit cutter, strict sync (v0.5)")
struct UnitCutterTests {
    /// Words 0.5 s apart, each 0.4 s long, from `t`.
    func words(_ s: String, from t: Double = 0) -> [TimedWord] {
        s.split(separator: " ").enumerated().map { i, w in
            TimedWord(String(w), start: t + Double(i) * 0.5, end: t + Double(i) * 0.5 + 0.4)
        }
    }
    let cfg = UnitCutter.Config(delay: 5, asrLag: 1, mtBudget: 1)  // budget: start + 3 s

    @Test("A sentence that fits the budget is one whole unit")
    func whole() {
        var c = UnitCutter(language: .english, config: cfg)
        let u = c.add(words("The cat sat on the mat."))
        #expect(u.map(\.text) == ["The cat sat on the mat."])
        #expect(u[0].whole)
    }

    @Test("A long sentence is cut at a clause boundary inside the budget")
    func clause() {
        var c = UnitCutter(language: .english, config: cfg)
        // words end at 0.4, 0.9, ... budget 3.0 → words 0..5 fit; "and" opens a clause at index 4.
        let u = c.add(words("We went to town and bought some bread for the whole week."))
        #expect(u.first?.text == "We went to town")
        #expect(u.first?.whole == false)
    }

    @Test("Without a sentence end, the clock decides at budget + lag")
    func deadline() {
        var c = UnitCutter(language: .english, config: cfg)
        #expect(c.add(words("I think that")).isEmpty)
        #expect(c.tick(now: 3.9).isEmpty)
        let u = c.tick(now: 4.0)
        #expect(u.map(\.text) == ["I think"])  // "that" opens a clause
    }

    @Test("Never ends a unit on an article when a better word fits")
    func phraseEnd() {
        var c = UnitCutter(language: .english, config: cfg)
        let u = c.add(words("Yesterday my brother bought the new car we all wanted."))
        #expect(u.first?.text.hasSuffix(" the") == false)
    }

    @Test("Every unit meets the sync rule unless its first word alone is too long")
    func syncRule() {
        var c = UnitCutter(language: .portuguesePT, config: cfg)
        var units = c.add(words("isto é uma frase muito longa que continua sem parar durante muito tempo e mais"))
        units += c.flush()
        for u in units.dropLast() { #expect(u.end + 1 + 1 <= u.start + 5 + 1e-9) }
        #expect(units.flatMap(\.words).count == 15)
    }
}
