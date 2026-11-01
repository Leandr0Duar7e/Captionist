import Testing

@testable import LSSCore

@Suite("DISP: caption stabilizer")
struct StabilizerTests {
    @Test("DISP-01: committed text never changes when a later draft arrives")
    func committedFrozen() {
        var st = CaptionStabilizer()
        st.applyTranslation(.committed(clause: 0, text: "Olá a todos,"), now: 0)
        st.applyTranslation(.draft(fromClause: 1, text: "como estão vocês hoje"), now: 0.1)
        let a = st.state(now: 0.1)
        #expect(a.lines.map(\.committed).joined(separator: " ").hasPrefix("Olá a todos,"))
        st.applyTranslation(.draft(fromClause: 1, text: "como está a correr"), now: 0.2)
        let b = st.state(now: 0.2)
        #expect(b.lines.map(\.committed).joined(separator: " ") == "Olá a todos,")
    }

    @Test("A stale draft that overlaps committed clauses is dropped")
    func staleDraft() {
        var st = CaptionStabilizer()
        st.applyTranslation(.draft(fromClause: 0, text: "um dois três"), now: 0)
        st.applyTranslation(.committed(clause: 0, text: "um, dois."), now: 0.1)
        #expect(st.state(now: 0.1).lines.allSatisfy { $0.provisional.isEmpty })
        st.applyTranslation(.draft(fromClause: 0, text: "atrasado"), now: 0.2)
        #expect(st.state(now: 0.2).lines.allSatisfy { $0.provisional.isEmpty })
    }

    @Test("Commits show in clause order even if one arrives early")
    func ordering() {
        var st = CaptionStabilizer()
        st.applyTranslation(.committed(clause: 1, text: "segundo"), now: 0)
        #expect(st.state(now: 0).isEmpty)
        st.applyTranslation(.committed(clause: 0, text: "primeiro"), now: 0.1)
        #expect(st.state(now: 0.1).lines.map(\.text) == ["primeiro segundo"])
    }

    @Test("DISP-02: provisional tail drops ending punctuation and masks the last word")
    func provisional() {
        #expect(
            CaptionStabilizer.provisional("antes que seja tarde demais.", maskLastWordFrom: 4) == [
                "antes", "que", "seja", "tarde",
            ])
        #expect(CaptionStabilizer.provisional("Olá.", maskLastWordFrom: 4) == ["Olá"])
    }

    @Test("DISP-03: fades after 4 s unchanged and starts clean afterwards")
    func fade() {
        var st = CaptionStabilizer()
        st.applyTranscript(TranscriptUpdate(newStable: ["hello"]), now: 0)
        #expect(!st.state(now: 3.9).isEmpty)
        #expect(st.state(now: 4.1).isEmpty)
        st.applyTranscript(TranscriptUpdate(newStable: ["again"]), now: 10)
        #expect(st.state(now: 10).lines.map(\.text) == ["again"])
    }

    @Test("DISP-04: at most 2 lines of at most 42 characters, newest kept")
    func layout() {
        var st = CaptionStabilizer()
        let words = (1...60).map { "word\($0)" }
        for (i, w) in words.enumerated() {
            st.applyTranscript(TranscriptUpdate(newStable: [w]), now: Double(i) * 0.1)
        }
        let s = st.state(now: 6)
        #expect(s.lines.count == 2)
        #expect(s.lines.allSatisfy { $0.text.count <= 42 })
        #expect(s.lines.last!.text.hasSuffix("word60"))
    }

    @Test("Transcribe mode: tentative words are provisional and replaced")
    func tentative() {
        var st = CaptionStabilizer()
        st.applyTranscript(TranscriptUpdate(newStable: ["Hej"], tentative: ["på", "dej"]), now: 0)
        #expect(st.state(now: 0).lines == [CaptionLine(committed: "Hej", provisional: "på dej")])
        st.applyTranscript(TranscriptUpdate(newStable: ["på", "dig"], tentative: []), now: 0.2)
        #expect(st.state(now: 0.2).lines == [CaptionLine(committed: "Hej på dig", provisional: "")])
    }
}

@Suite("Punctuation from streaming engines")
struct PunctuationTests {
    @Test("A lone period sticks to the previous word and still closes a clause")
    func lonePeriod() {
        var st = CaptionStabilizer()
        st.applyTranscript(TranscriptUpdate(newStable: ["a", "ball"]), now: 0)
        st.applyTranscript(TranscriptUpdate(newStable: ["."]), now: 0.1)
        #expect(st.state(now: 0.1).lines.map(\.text) == ["a ball."])
        #expect(TextSanitizer().cleanWords(["ball", "."]) == ["ball", "."])
        var seg = ClauseSegmenter()
        #expect(seg.append(["a", "ball", "."]).map(\.text) == ["a ball ."])
    }
}
