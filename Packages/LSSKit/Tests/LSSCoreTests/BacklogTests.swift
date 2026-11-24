import Foundation
import Testing

@testable import LSSCore

/// 10 s of audio delivered at once, as when capture runs ahead of a slow engine.
private struct BurstSource: AudioSource {
    func start() async throws -> AsyncStream<[Float]> {
        AsyncStream { c in
            for _ in 0..<100 { c.yield([Float](repeating: 0.1, count: 1600)) }  // 100 × 0.1 s
            c.finish()
        }
    }
    func stop() async {}
}

/// Far slower than real time; records what it was fed and how often it was reset.
private actor SlowEngine: SpeechEngine {
    nonisolated let id = "slow"
    var fed = 0
    var resets = 0
    func load() async throws {}
    func warmUp() async throws {}
    func feed(_ samples: [Float]) async throws -> TranscriptUpdate {
        fed += samples.count
        try await Task.sleep(for: .milliseconds(20))
        return TranscriptUpdate(now: Double(fed) / 16_000)
    }
    func flush() async throws -> TranscriptUpdate { TranscriptUpdate(now: Double(fed) / 16_000) }
    func reset() async {
        resets += 1
        fed = 0
    }
}

private final class Events: @unchecked Sendable {
    let lock = NSLock()
    var dropped = 0.0
    var ended = false
    func add(_ e: PipelineEvent) {
        lock.withLock {
            if case .backlogDropped(let s) = e { dropped += s }
            if case .audioEnded = e { ended = true }
        }
    }
}

@Suite("RT-02: queued audio stays bounded when decoding falls behind")
struct BacklogTests {
    @Test("At most `maxBacklog` s wait; the oldest is dropped, reported, and the engine restarts")
    func bounded() async throws {
        let engine = SlowEngine()
        let events = Events()
        var config = PipelineCoordinator.Configuration(source: .english, mode: .transcribe)
        config.maxBacklog = 3
        let p = PipelineCoordinator(
            config: config, audio: BurstSource(), speech: engine, vad: nil, plan: nil,
            onCaption: { _ in }, onEvent: { events.add($0) })
        try await p.start()
        for _ in 0..<300 where !events.lock.withLock({ events.ended }) { try await Task.sleep(for: .milliseconds(20)) }
        await p.stop()
        #expect(await p.maxQueuedSeconds <= 3.0 + 1e-9)
        #expect(events.lock.withLock { events.dropped } > 5)
        #expect(await engine.resets >= 1)
    }
}
