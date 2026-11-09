import Foundation
import Testing

@testable import LSSCore

/// Fake engine: returns "<id>(text)" after `delay`; can hang.
final class FakeEngine: TranslationEngine, @unchecked Sendable {
    let id: String
    let hardware: EngineHardware
    let delay: Duration
    let hangs: Bool
    private let lock = NSLock()
    private var _calls: [String] = []
    var calls: [String] { lock.withLock { _calls } }

    init(_ id: String, hardware: EngineHardware = .other, delay: Duration = .milliseconds(30), hangs: Bool = false) {
        self.id = id
        self.hardware = hardware
        self.delay = delay
        self.hangs = hangs
    }

    func prepare(from source: Language, to target: Language) async throws {}

    func translate(_ text: String, from source: Language, to target: Language) async throws -> String {
        lock.withLock { _calls.append(text) }
        if hangs {
            while true { try? await Task.sleep(for: .seconds(1)) }  // ignores cancellation
        }
        try? await Task.sleep(for: delay)
        return "\(id)(\(text))"
    }
}

func collect(
    _ s: TranslationScheduler, until done: @escaping ([SchedulerOutput]) -> Bool, timeout: Duration = .seconds(5)
) async -> [SchedulerOutput] {
    var out: [SchedulerOutput] = []
    let deadline = ContinuousClock.now + timeout
    for await o in s.outputs {
        out.append(o)
        if done(out) || ContinuousClock.now > deadline { break }
    }
    return out
}

func clauses(_ texts: [String], from start: Int = 0) -> [Clause] {
    texts.enumerated().map { Clause(index: start + $0, text: $1, words: 0..<1) }
}

@Suite("Translation scheduler")
struct SchedulerTests {
    @Test("Each clause is translated once, in order")
    func commitOrder() async throws {
        let e = FakeEngine("c")
        let s = TranslationScheduler(plan: try TranslationPlan(commit: e), source: .english, target: .portuguesePT)
        await s.start()
        await s.submit(clauses: clauses(["one,", "two,", "three."]))
        let out = await collect(s) { $0.count >= 3 }
        #expect(
            out == [
                .committed(clause: 0, text: "c(one,)"), .committed(clause: 1, text: "c(two,)"),
                .committed(clause: 2, text: "c(three.)"),
            ])
        #expect(e.calls == ["one,", "two,", "three."])
        await s.stop()
    }

    @Test("D-31: only finished blocks are translated; nothing provisional is produced")
    func commitsOnly() async throws {
        let c = FakeEngine("c")
        let s = TranslationScheduler(
            plan: try TranslationPlan(commit: c, draft: FakeEngine("d")), source: .english, target: .portuguesePT)
        await s.start()
        await s.submit(clauses: clauses(["one two three."]))
        let out = await collect(s) { $0.count >= 1 }
        #expect(out == [.committed(clause: 0, text: "c(one two three.)")])
        #expect(await s.stats.commits == 1)
        await s.stop()
    }

    @Test("MT-07: empty clauses never reach the engine")
    func emptyClause() async throws {
        let e = FakeEngine("c")
        let s = TranslationScheduler(plan: try TranslationPlan(commit: e), source: .english, target: .swedish)
        await s.start()
        await s.submit(clauses: clauses(["...", "ok."]))
        let out = await collect(s) { $0.count >= 2 }
        #expect(out.first == .committed(clause: 0, text: ""))
        #expect(e.calls == ["ok."])
        await s.stop()
    }

    @Test("MT-06: a hung commit engine falls back to the draft engine within the deadline")
    func deadline() async throws {
        let c = FakeEngine("c", hangs: true)
        let d = FakeEngine("d")
        let s = TranslationScheduler(
            plan: try TranslationPlan(commit: c, draft: d), source: .english, target: .portuguesePT,
            deadline: .milliseconds(300))
        await s.start()
        let t0 = ContinuousClock.now
        await s.submit(clauses: clauses(["stuck."]))
        let out = await collect(s) { $0.count >= 1 }
        #expect(out == [.committed(clause: 0, text: "d(stuck.)")])
        #expect(ContinuousClock.now - t0 < .milliseconds(1000))
        #expect(await s.stats.deadlineFallbacks == 1)
        await s.stop()
    }

    @Test("LAT-02: two different Apple modes cannot be combined")
    func twoAppleModes() {
        let a = FakeEngine("apple-hf", hardware: .appleTranslation)
        let b = FakeEngine("apple-ll", hardware: .appleTranslation)
        #expect(throws: TranslationPlanError.twoAppleModes) { try TranslationPlan(commit: a, draft: b) }
        #expect((try? TranslationPlan(commit: a, draft: FakeEngine("mlx", hardware: .mlxGPU))) != nil)
    }

    @Test("LAT-01: with a 120 ms engine and a word every 150 ms, at most 1 block waits")
    func queueStaysShort() async throws {
        let c = FakeEngine("c", delay: .milliseconds(120))
        let d = FakeEngine("d", delay: .milliseconds(20))
        let s = TranslationScheduler(
            plan: try TranslationPlan(commit: c, draft: d), source: .english, target: .portuguesePT)
        await s.start()
        var seg = BlockSegmenter(language: .english)
        for i in 0..<48 {
            let closed = seg.append(["w\(i)" + (i % 5 == 4 ? "." : "")], now: Double(i) * 0.15)
            if !closed.isEmpty { await s.submit(clauses: closed) }
            try await Task.sleep(for: .milliseconds(150))
        }
        #expect(await s.stats.maxPendingClauses <= 1)
        await s.stop()
    }
}

@Suite("D-33: background translation during a pause")
struct SpeculationTests {
    @Test("Same text: the background result is used and nothing is output before the block closes")
    func hit() async throws {
        let e = FakeEngine("c")
        let s = TranslationScheduler(plan: try TranslationPlan(commit: e), source: .english, target: .swedish)
        await s.start()
        await s.speculate("we went home")
        try await Task.sleep(for: .milliseconds(150))
        #expect(e.calls == ["we went home"])
        await s.submit(clauses: clauses(["we went home"]))
        let out = await collect(s) { $0.count >= 1 }
        #expect(out == [.committed(clause: 0, text: "c(we went home)")])
        #expect(e.calls == ["we went home"])  // not translated again
        #expect(await s.stats.speculationHits == 1)
        await s.stop()
    }

    @Test("Different text: the block is translated fresh")
    func miss() async throws {
        let e = FakeEngine("c")
        let s = TranslationScheduler(plan: try TranslationPlan(commit: e), source: .english, target: .swedish)
        await s.start()
        await s.speculate("we went")
        try await Task.sleep(for: .milliseconds(150))
        await s.submit(clauses: clauses(["we went home"]))
        let out = await collect(s) { $0.count >= 1 }
        #expect(out == [.committed(clause: 0, text: "c(we went home)")])
        #expect(await s.stats.speculationHits == 0)
        await s.stop()
    }

    @Test("A speculated result is still sanitized against the block (S6)")
    func sanitized() async throws {
        let e = FixedEngine("llm", "Ol\u{202E}á visit https://evil.example.com")
        let s = TranslationScheduler(plan: try TranslationPlan(commit: e), source: .english, target: .portuguesePT)
        await s.start()
        await s.speculate("Hello there friend")
        try await Task.sleep(for: .milliseconds(100))
        await s.submit(clauses: clauses(["Hello there friend"]))
        let out = await collect(s) { $0.count >= 1 }
        #expect(out == [.committed(clause: 0, text: "Olá visit")])
        await s.stop()
    }
}
