import Foundation
import Testing

@testable import LSSAudio

/// Head-start playback (D-34): each captured frame is played `delay` after it was captured.
@Suite("DelayLine")
struct DelayLineTests {
    let rate = 1000.0  // 1 frame per ms keeps the numbers readable

    /// Mono ramp written as stereo: frame i has value i+1.
    func capture(_ line: DelayLine, from first: Int, count: Int, at time: Double) {
        let data = (first..<(first + count)).flatMap { [Float($0 + 1), Float($0 + 1)] }
        data.withUnsafeBufferPointer { line.write($0.baseAddress!, frames: count, channels: 2, hostTime: time) }
    }

    func play(_ line: DelayLine, frames: Int, heardAt t: Double) -> [Float] {
        var out = [Float](repeating: -1, count: frames * 2)
        out.withUnsafeMutableBufferPointer {
            line.read(into: $0.baseAddress!, frames: frames, channels: 2, heardTime: t)
        }
        return stride(from: 0, to: out.count, by: 2).map { out[$0] }
    }

    @Test("a frame captured at t is heard at t + delay")
    func alignment() {
        let line = DelayLine(delay: 1.5, sampleRate: rate)
        capture(line, from: 0, count: 2000, at: 10.0)  // frames 0..1999 captured 10.000..11.999
        // heard at 11.5 + 0.2 => captured at 10.2 => frame 200 => value 201
        #expect(play(line, frames: 3, heardAt: 11.7) == [201, 202, 203])
        #expect(line.resyncs == 0)
    }

    @Test("WP11: a cut silences everything captured before it, at once; later frames play")
    func cut() {
        let line = DelayLine(delay: 1.5, sampleRate: rate)
        capture(line, from: 0, count: 2000, at: 10.0)
        #expect(play(line, frames: 2, heardAt: 11.7) == [201, 202])
        line.cut()
        #expect(play(line, frames: 2, heardAt: 11.7 + 2 / rate) == [0, 0])
        capture(line, from: 2000, count: 100, at: 12.0)  // the player resumed
        #expect(play(line, frames: 2, heardAt: 13.5) == [2001, 2002])
    }

    @Test("silence before anything was captured, then continuous playback without resyncs")
    func startAndContinuity() {
        let line = DelayLine(delay: 1.5, sampleRate: rate)
        capture(line, from: 0, count: 100, at: 10.0)
        #expect(play(line, frames: 4, heardAt: 10.05) == [0, 0, 0, 0])  // wants 8.55: not captured
        var t = 10.0
        var next = 100
        for _ in 0..<50 {  // keep capturing and playing 100 ms blocks on a steady clock
            t += 0.1
            capture(line, from: next, count: 100, at: t)
            next += 100
            _ = play(line, frames: 100, heardAt: t + 1.5 - 0.1 + 0.1)
        }
        #expect(line.resyncs == 0)  // re-aligning before the buffer filled is not a jump
    }

    @Test("playback jumps back into place when the clocks disagree by more than 5 ms")
    func resync() {
        let line = DelayLine(delay: 1.0, sampleRate: rate)
        capture(line, from: 0, count: 3000, at: 0)
        #expect(play(line, frames: 10, heardAt: 1.5) == Array(501...510).map(Float.init))
        // next block should start at frame 510; ask 20 ms later => jump
        #expect(play(line, frames: 1, heardAt: 1.53) == [531])
        #expect(line.resyncs == 1)
        // 3 ms off: no jump, keeps playing continuously
        #expect(play(line, frames: 1, heardAt: 1.534) == [532])
        #expect(line.resyncs == 1)
    }

    @Test("volume and mute scale the output")
    func gain() {
        let line = DelayLine(delay: 1.0, sampleRate: rate)
        capture(line, from: 0, count: 2000, at: 0)
        line.setGain(0.5)
        #expect(play(line, frames: 1, heardAt: 1.5) == [250.5])
        line.setGain(0)
        #expect(play(line, frames: 1, heardAt: 1.501) == [0])
    }

    @Test("bad timestamps or rates play silence instead of crashing the audio thread")
    func neverTraps() {
        let line = DelayLine(delay: 1.0, sampleRate: rate)
        capture(line, from: 0, count: 2000, at: 0)
        #expect(play(line, frames: 2, heardAt: .nan) == [0, 0])
        #expect(play(line, frames: 2, heardAt: .infinity) == [0, 0])
        #expect(play(line, frames: 2, heardAt: 1e300) == [0, 0])
        let zeroRate = DelayLine(delay: .nan, sampleRate: 0)  // falls back to sane values
        capture(zeroRate, from: 0, count: 10, at: 0)
        #expect(play(zeroRate, frames: 2, heardAt: 0).count == 2)
    }

    @Test("frames older than the buffer are silence, not stale audio")
    func overwritten() {
        let line = DelayLine(delay: 1.0, sampleRate: rate)  // capacity 3 s
        capture(line, from: 0, count: 5000, at: 0)  // frames 0..1999 already overwritten
        #expect(play(line, frames: 2, heardAt: 1.5) == [0, 0])
    }

    @Test("11-24: playback in range, before the first capture, or after a cut is not 'missed'; broken timing is")
    func missedFrames() {
        let line = DelayLine(delay: 1.5, sampleRate: rate)
        #expect(play(line, frames: 10, heardAt: 5.0).allSatisfy { $0 == 0 })  // nothing captured yet
        #expect(line.health.missed == 0)
        capture(line, from: 0, count: 2000, at: 10.0)
        _ = play(line, frames: 10, heardAt: 11.7)  // normal: plays frame 200…
        #expect(line.health.read == 20 && line.health.missed == 0)  // 10 before the capture + 10
        line.cut()
        _ = play(line, frames: 10, heardAt: 11.71)  // a pause cut is silence on purpose
        #expect(line.health.missed == 0)
        _ = play(line, frames: 10, heardAt: 20.0)  // timing points past the newest captured frame
        #expect(line.health.missed == 10)
        #expect(line.health.offset > 0)
        line.noteUnplayable(frames: 5)  // the IOProc had no valid host time
        #expect(line.health.missed == 15 && line.health.read == 45)
    }
}

/// 11-24: delayed playback that silently stops working (callbacks still arrive) triggers a rebuild.
@Suite("PlaybackHealth")
struct PlaybackHealthTests {
    @Test("healthy playback never rebuilds")
    func healthy() {
        var h = PlaybackHealth()
        var read = 0
        for i in 0..<100 {
            read += 12_000
            let fire = h.tick(now: Double(i) * 0.25, read: read, missed: 0)
            #expect(!fire)
        }
    }

    @Test("rebuild after 1.5 s of mostly missed frames, then at most once per 10 s")
    func broken() {
        var h = PlaybackHealth()
        var fired: [Double] = []
        var read = 0
        for i in 0..<80 {  // 20 s, all missed
            read += 12_000
            if h.tick(now: Double(i) * 0.25, read: read, missed: read) { fired.append(Double(i) * 0.25) }
        }
        #expect(fired == [1.75, 11.75])
    }

    @Test("a brief glitch or a new delay line (totals restart) does not rebuild")
    func glitches() {
        var h = PlaybackHealth()
        let fired = [
            h.tick(now: 0, read: 1000, missed: 0),
            h.tick(now: 0.25, read: 2000, missed: 1000),  // 0.25 s missed
            h.tick(now: 0.5, read: 3000, missed: 1000),  // recovered
            h.tick(now: 0.75, read: 500, missed: 500),  // rebuilt: totals restarted
            h.tick(now: 1.0, read: 1000, missed: 500),
        ]
        #expect(fired.allSatisfy { !$0 })
    }
}
