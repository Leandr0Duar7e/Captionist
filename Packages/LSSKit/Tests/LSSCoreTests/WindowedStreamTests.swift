import Testing

@testable import LSSCore

@Suite("ASR-18: shared windowed loop (every speech engine)")
struct WindowedStreamTests {
    let second = [Float](repeating: 0.1, count: 16_000)

    @Test("A window is due every hop, covers at most `window` s, and ends at now")
    func schedule() {
        var s = WindowedStream(.init(window: 3, hop: 1, rightContext: 1, seamTolerance: 0.16))
        #expect(s.append(Array(second.prefix(8_000))) == nil)
        let w = s.append(Array(second.prefix(8_000)))
        #expect(w?.start == 0 && w?.end == 1)
        _ = s.commit([], of: w!, decodeSeconds: 0.01)
        for _ in 0..<5 {
            if let w = s.append(second) {
                #expect(w.end - w.start <= 3 + 1e-9)
                #expect(abs(w.end - s.now) < 1e-9)
                _ = s.commit([], of: w, decodeSeconds: 0.01)
            }
        }
    }

    @Test("reset() restarts the clock at 0 (the Swedish bug of 11-22 can't recur)")
    func resetClock() {
        var s = WindowedStream(.init(window: 15, hop: 1, rightContext: 1, seamTolerance: 0.16))
        for _ in 0..<10 { if let w = s.append(second) { _ = s.commit([], of: w, decodeSeconds: 0) } }
        #expect(s.now == 10)
        s.reset()
        #expect(s.now == 0)
        let w = s.append(second)
        #expect(w?.start == 0 && w?.end == 1)
    }

    @Test("A decode slower than the hop delays the next window instead of building a backlog")
    func slowDecode() {
        var s = WindowedStream(.init(window: 15, hop: 1, rightContext: 1, seamTolerance: 0.16))
        let w = s.append(second)!
        _ = s.commit([], of: w, decodeSeconds: 2)  // next due ≥ 2.2 s later
        #expect(s.append(second) == nil)
        #expect(s.append(second) == nil)
        #expect(s.append(second) != nil)
    }

    @Test("Words with right context are committed with their times")
    func commits() {
        var s = WindowedStream(.init(window: 15, hop: 1, rightContext: 1, seamTolerance: 0.16))
        _ = s.append(second)
        let w = s.append(second)!  // 0…2 s
        let u = s.commit(
            [TimedWord("hej", start: 0.2, end: 0.5), TimedWord("du", start: 1.6, end: 1.9)], of: w, decodeSeconds: 0)
        #expect(u.newStable == ["hej"])
        #expect(u.words.first?.start == 0.2)
        #expect(u.tentative == ["du"])
    }
}
