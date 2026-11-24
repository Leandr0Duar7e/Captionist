import Foundation
import Testing
import os

@testable import LSSCore

/// Plays a script of (seconds, sound?) in 0.1 s blocks.
private struct ScriptSource: AudioSource {
    let script: [(Double, Bool)]
    func start() async throws -> AsyncStream<[Float]> {
        let script = script
        return AsyncStream { c in
            for (seconds, sound) in script {
                for _ in 0..<Int((seconds * 10).rounded()) {
                    c.yield([Float](repeating: sound ? 0.1 : 0, count: 1600))
                }
            }
            c.finish()
        }
    }
    func stop() async {}
}

private actor NullEngine: SpeechEngine {
    nonisolated let id = "null"
    var fed = 0
    func load() async throws {}
    func warmUp() async throws {}
    func feed(_ samples: [Float]) async throws -> TranscriptUpdate {
        fed += samples.count
        return TranscriptUpdate(now: Double(fed) / 16_000)
    }
    func flush() async throws -> TranscriptUpdate { TranscriptUpdate(now: Double(fed) / 16_000) }
    func reset() async { fed = 0 }
}

/// v0.5 WP11 + user test 11-24: zeros after a film = pause (sound is cut); zeros after a short
/// sound such as a notification chime are not, so the chime is still heard.
@Suite("Pause detection")
struct PauseDetectionTests {
    func pauses(_ script: [(Double, Bool)]) async throws -> Int {
        let state = OSAllocatedUnfairLock(initialState: (pauses: 0, ended: false))
        var config = PipelineCoordinator.Configuration(source: .english, mode: .transcribe)
        config.maxBacklog = .infinity  // the script arrives at once: no real-time backlog cap here
        let p = PipelineCoordinator(
            config: config, audio: ScriptSource(script: script),
            speech: NullEngine(), vad: nil, plan: nil, onCaption: { _ in },
            onEvent: { e in
                state.withLock {
                    if case .digitalSilence(true) = e { $0.pauses += 1 }
                    if case .audioEnded = e { $0.ended = true }
                }
            })
        try await p.start()
        for _ in 0..<500 where !state.withLock({ $0.ended }) { try await Task.sleep(for: .milliseconds(10)) }
        await p.stop()
        return state.withLock { $0.pauses }
    }

    @Test("a film paused after playing is a pause")
    func filmPause() async throws {
        #expect(try await pauses([(3, true), (1, false)]) == 1)
    }

    @Test("a 1 s chime followed by silence is not a pause")
    func chime() async throws {
        #expect(try await pauses([(1, true), (1, false), (1, true), (1, false)]) == 0)
    }

    @Test("short gaps inside a film do not break it; silence before any sound is not a pause")
    func gaps() async throws {
        #expect(try await pauses([(1, false), (1, true), (0.2, false), (1.5, true), (1, false)]) == 1)
    }
}
