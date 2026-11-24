import Testing

@testable import LSSCore

@Suite("DISP-10: professional subtitle timing (v0.5)")
struct SubtitleTimerTests {
    @Test("On when the first word is heard, off at last word + tail (reading time permitting)")
    func onOff() {
        var t = SubtitleTimer()
        t.add(index: 0, text: "Hello there.", start: 10, end: 11, now: 5)
        #expect(t.state(now: 9.9).isEmpty)
        #expect(t.state(now: 10.0).lines == ["Hello there."])
        #expect(!t.state(now: 11.4).isEmpty)
        #expect(t.state(now: 11.6).isEmpty)
    }

    @Test("Close subtitles chain; a pause clears the screen")
    func chainAndBlank() {
        var t = SubtitleTimer()
        t.add(index: 0, text: "One.", start: 0, end: 1, now: 0)
        t.add(index: 1, text: "Two.", start: 1.8, end: 2.5, now: 0)  // gap 0.3 after 1.5 → chain
        t.add(index: 2, text: "Three.", start: 6, end: 7, now: 0)  // long pause
        #expect(t.state(now: 1.7).lines == ["One."])
        #expect(t.state(now: 1.8).lines == ["Two."])
        #expect(t.state(now: 4.0).isEmpty)
        #expect(t.state(now: 6.0).lines == ["Three."])
    }

    @Test("A late translation shows from when it is ready; units keep their order")
    func lateAndOrder() {
        var t = SubtitleTimer()
        t.add(index: 1, text: "Second.", start: 3, end: 4, now: 0)
        #expect(t.state(now: 3.5).isEmpty)  // waits for unit 0
        t.add(index: 0, text: "First.", start: 0, end: 1, now: 3.2)
        #expect(t.state(now: 3.5).lines == ["Second."])
    }

    @Test("Long text splits into ≤ 2 × 42 character subtitles with shared-out times")
    func split() {
        let t = SubtitleTimer()
        let text = String(repeating: "word ", count: 40).trimmingCharacters(in: .whitespaces)  // 199 chars
        let parts = t.split(.init(text: text, start: 0, end: 10))
        #expect(parts.count == 3)
        #expect(parts.allSatisfy { $0.text.count <= 84 })
        #expect(abs(parts.last!.end - 10) < 1e-9)
        #expect(zip(parts, parts.dropFirst()).allSatisfy { $0.end <= $1.start + 1e-9 })
    }

    @Test("DISP-04: long subtitles use two balanced lines, split after punctuation when close")
    func lines() {
        #expect(CaptionLines.lines("Short line.", maxChars: 42) == ["Short line."])
        let l = CaptionLines.lines("We went to the market yesterday, and we bought some fresh bread.", maxChars: 42)
        #expect(l == ["We went to the market yesterday,", "and we bought some fresh bread."])
    }
}
