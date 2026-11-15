import Testing

@testable import LSSCore

func texts(_ c: [Clause]) -> [String] { c.map(\.text) }

func words(_ s: String) -> [String] { s.split(separator: " ").map(String.init) }

@Suite("SEG: caption blocks (D-32)")
struct BlockSegmenterTests {
    @Test("A sentence end closes a block from 2 words")
    func sentence() {
        var s = BlockSegmenter(language: .english)
        #expect(texts(s.append(words("Hello there. How"), now: 0)) == ["Hello there."])
        #expect(s.open == ["How"])
        #expect(texts(s.append(["now?"], now: 0)) == ["How now?"])
    }

    @Test("A block records when its first word arrived (head start, D-34)")
    func firstWordAt() {
        var s = BlockSegmenter(language: .english)
        _ = s.append(["Hello"], now: 3.0)
        let closed = s.append(["world."], now: 3.4)
        #expect(closed.map(\.firstWordAt) == [3.0])
    }

    @Test("A one-word sentence waits to merge with the next words")
    func shortSentence() {
        var s = BlockSegmenter(language: .english)
        #expect(s.append(["Yes."], now: 0).isEmpty)
        #expect(texts(s.append(words("I agree."), now: 0)) == ["Yes. I agree."])
    }

    @Test("A pause closes a block of 4+ words, but not after a word that needs what follows")
    func pause() {
        var s = BlockSegmenter(language: .english)
        _ = s.append(words("we went to the"), now: 0)
        #expect(s.pause(silence: 0.5).isEmpty)  // ends in "the"
        _ = s.append(["park"], now: 0)
        #expect(texts(s.pause(silence: 0.5)) == ["we went to the park"])
        _ = s.append(words("so"), now: 1)
        #expect(s.pause(silence: 0.5).isEmpty)  // too short
        #expect(texts(s.pause(silence: 2.0)) == ["so"])  // long pause closes anything
    }

    @Test("From 5 words a comma or a clause word cuts; before that it does not")
    func soft() {
        var s = BlockSegmenter(language: .english)
        #expect(s.append(words("Well, I think"), now: 0).isEmpty)
        #expect(texts(s.append(words("we should go home, said"), now: 0)) == ["Well, I think we should go home,"])
        var t = BlockSegmenter(language: .english)
        #expect(
            texts(t.append(words("I really do think this is it and then"), now: 0)) == ["I really do think this is it"])
        #expect(t.open == ["and", "then"])
    }

    @Test("Portuguese and Swedish clause words")
    func languages() {
        var pt = BlockSegmenter(language: .portuguesePT)
        #expect(
            texts(pt.append(words("eu acho muito bem feito isto tudo que"), now: 0)) == [
                "eu acho muito bem feito isto tudo"
            ])
        var sv = BlockSegmenter(language: .swedish)
        #expect(
            texts(sv.append(words("jag tror inte riktigt på det här eftersom"), now: 0)) == [
                "jag tror inte riktigt på det här"
            ])
    }

    @Test("Hard cap at 15 words cuts at the best point among the last four")
    func maxWords() {
        var s = BlockSegmenter(language: .english)
        let closed = s.append(
            words("one two three four five six seven eight nine ten eleven twelve the fourteen fifteen"), now: 0)
        // after "nine" beats after "the"; "ten eleven" stay... best = latest cuttable among last 4
        #expect(closed.count == 1)
        #expect(!closed[0].text.hasSuffix("the"))
        #expect(closed[0].words.count + s.open.count == 15)
    }

    @Test("Time cap closes a block open for maxSeconds")
    func maxSeconds() {
        var s = BlockSegmenter(language: .english)
        _ = s.append(words("one two three four"), now: 0)
        #expect(s.tick(now: 1).isEmpty)
        #expect(texts(s.tick(now: 4.5)) == ["one two three four"])
    }

    @Test("A lone period sticks to the open word, or is dropped after a pause cut")
    func lonePunctuation() {
        var s = BlockSegmenter(language: .english)
        #expect(texts(s.append(words("a red ball ."), now: 0)) == ["a red ball."])
        #expect(s.append(["."], now: 0).isEmpty)
        #expect(s.open.isEmpty)
    }

    @Test("Word-by-word input gives the same blocks as a batch")
    func incremental() {
        let all = words("Hi there, my friend. It is good to see you again because it has been so long, really.")
        var batch = BlockSegmenter(language: .english)
        let b = batch.append(all, now: 0) + batch.closeAll()
        var inc = BlockSegmenter(language: .english)
        var i: [Clause] = []
        for w in all { i += inc.append([w], now: 0) }
        i += inc.closeAll()
        #expect(b == i)
        #expect(b.map(\.index) == Array(0..<b.count))
        #expect(b.flatMap { words($0.text) } == all)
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

@Suite("D-33: text a pause would close")
struct PauseTextTests {
    @Test("Includes the pending word; nil when the pause would not close the block")
    func pauseText() {
        var s = BlockSegmenter(language: .english)
        _ = s.append(words("we went to the"), now: 0)
        #expect(s.textIfPauseCloses(adding: ["park"]) == "we went to the park")
        #expect(s.textIfPauseCloses(adding: []) == nil)  // ends in "the"
        var t = BlockSegmenter(language: .english)
        _ = t.append(["so"], now: 0)
        #expect(t.textIfPauseCloses(adding: ["yes"]) == nil)  // too short
    }
}

@Suite("D-33: cut before a clause word that is still being recognized")
struct PeekTests {
    @Test("A growing clause word closes the block; other words don't")
    func peek() {
        var s = BlockSegmenter(language: .portuguesePT)
        _ = s.append(words("eu acho isto bem"), now: 0)
        #expect(s.peek(growing: "porque").map(\.text) == ["eu acho isto bem"])
        var t = BlockSegmenter(language: .portuguesePT)
        _ = t.append(words("eu acho isto bem"), now: 0)
        #expect(t.peek(growing: "feito").isEmpty)
        #expect(t.peek(growing: nil).isEmpty)
        var u = BlockSegmenter(language: .portuguesePT)
        _ = u.append(words("eu vou para a"), now: 0)
        #expect(u.peek(growing: "que").isEmpty)  // "a" needs what follows
    }
}
