import Testing

@testable import LSSCore

/// A decoder that "hears" one word per second of audio, at the middle of each second.
private final class FakeDecoder: WindowDecoder, @unchecked Sendable {
    let id = "fake"
    func load() async throws {}
    func decode(_ samples: [Float], start: Double) throws -> [TimedWord] {
        (0..<(samples.count / 16_000)).map { i in
            TimedWord("w", start: start + Double(i) + 0.4, end: start + Double(i) + 0.6)
        }
    }
}

@Suite("ASR-19: one speech engine shell for every language (no per-language drift)")
struct WindowedSpeechEngineTests {
    let second = [Float](repeating: 0.1, count: 16_000)

    @Test("Every language uses the same loop rhythm (hop, right context); window and lag are per-engine data")
    func sameLoopForAllLanguages() {
        for s in Language.allCases.map(EngineMatrix.speech(for:)) {
            #expect(s.stream.hop == 1 && s.stream.rightContext == 1)
            #expect((5...15).contains(s.stream.window) && (1.5...3).contains(s.commitLag))
        }
    }

    @Test("Using the engine before load() is an error, not a crash")
    func notLoaded() async {
        let e = WindowedSpeechEngine(decoder: FakeDecoder(), config: EngineMatrix.speech(for: .swedish).stream)
        await #expect(throws: EngineError.notLoaded(engine: "fake")) { try await e.warmUp() }
    }

    @Test("Updates carry the engine clock, and reset() restarts it at 0")
    func clock() async throws {
        let e = WindowedSpeechEngine(decoder: FakeDecoder(), config: EngineMatrix.speech(for: .english).stream)
        try await e.load()
        var last = TranscriptUpdate()
        for _ in 0..<5 { last = try await e.feed(second) }
        #expect(last.now == 5)
        #expect(!last.words.isEmpty)
        await e.reset()
        let u = try await e.feed(second)
        #expect(u.now == 1)
        #expect(u.words.allSatisfy { $0.start < 1 })
    }
}
