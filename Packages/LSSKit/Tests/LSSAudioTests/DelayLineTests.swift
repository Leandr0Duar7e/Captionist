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
}
