import Testing

@testable import LSSCore

@Suite("DISP: one finished block at a time (D-31)")
struct PresenterTests {
    @Test("DISP-01: a new block replaces the previous one; nothing else is shown")
    func replaces() {
        var p = BlockPresenter()
        p.add(index: 0, text: "Olá a todos.", now: 0)
        #expect(p.state(now: 0.1).lines == ["Olá a todos."])
        p.add(index: 1, text: "Como estão?", now: 1.5)
        #expect(p.state(now: 1.6).lines == ["Como estão?"])
    }

    @Test("Blocks show in order even if translations finish out of order")
    func order() {
        var p = BlockPresenter()
        p.add(index: 1, text: "segundo", now: 0)
        #expect(p.state(now: 0).isEmpty)
        p.add(index: 0, text: "primeiro", now: 0.1)
        #expect(p.state(now: 0.1).lines == ["primeiro"])
        p.advance(now: 1.2)
        #expect(p.state(now: 1.2).lines == ["segundo"])
    }

    @Test("Head start (D-34): a ready block waits until its first word is heard, then shows")
    func notBefore() {
        var p = BlockPresenter()
        p.add(index: 0, text: "cedo demais", now: 1.0, notBefore: 2.4)
        #expect(p.state(now: 1.0).isEmpty)
        p.advance(now: 2.3)
        #expect(p.state(now: 2.3).isEmpty)
        p.advance(now: 2.4)
        #expect(p.state(now: 2.4).lines == ["cedo demais"])
        // a block that is ready only after its words were heard shows at once
        p.add(index: 1, text: "tarde", now: 5.0, notBefore: 3.0)
        #expect(p.state(now: 5.0).lines == ["tarde"])
    }

    @Test("A block stays at least 1 s before the next one replaces it")
    func minShow() {
        var p = BlockPresenter()
        p.add(index: 0, text: "um", now: 0)
        p.add(index: 1, text: "dois", now: 0.3)
        #expect(p.state(now: 0.3).lines == ["um"])
        p.advance(now: 1.0)
        #expect(p.state(now: 1.0).lines == ["dois"])
    }

    @Test("DISP-05: with a backlog, skip to the newest block")
    func backlog() {
        var p = BlockPresenter()
        for i in 0..<5 { p.add(index: i, text: "b\(i)", now: 0) }
        p.advance(now: 1.0)
        #expect(p.state(now: 1.0).lines == ["b4"])
    }

    @Test("Empty translations are skipped")
    func empty() {
        var p = BlockPresenter()
        p.add(index: 0, text: "", now: 0)
        p.add(index: 1, text: "ok", now: 0)
        #expect(p.state(now: 0).lines == ["ok"])
    }

    @Test("DISP-03: a block fades after its reading time + 1.5 s (2…6 s)")
    func fade() {
        var p = BlockPresenter()
        p.add(index: 0, text: "curto", now: 0)
        #expect(!p.state(now: 1.9).isEmpty)
        #expect(p.state(now: 2.0).isEmpty)
        #expect(BlockPresenter.fadeAfter(String(repeating: "x", count: 200)) == 6)
    }

    @Test("DISP-04: long blocks use two balanced lines, split after punctuation when close")
    func layout() {
        let l = BlockPresenter.lines("Ele disse que a reunião mudou, por causa do feriado de quinta.", maxChars: 42)
        #expect(l.count == 2)
        #expect(l[0].hasSuffix("mudou,"))
        #expect(BlockPresenter.lines("Curto.", maxChars: 42) == ["Curto."])
    }
}
