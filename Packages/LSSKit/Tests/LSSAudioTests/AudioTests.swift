import Foundation
import Testing

@testable import LSSAudio

@Suite("LSSAudio")
struct AudioTests {
    @Test("SPSC ring keeps order across wrap-around and drops when full")
    func ring() {
        let r = SPSCRing(capacity: 10)
        var a: [Float] = [1, 2, 3, 4, 5, 6, 7]
        r.write(&a, count: 7)
        #expect(r.read(max: 5) == [1, 2, 3, 4, 5])
        var b: [Float] = [8, 9, 10, 11, 12]
        r.write(&b, count: 5)
        #expect(r.read() == [6, 7, 8, 9, 10, 11, 12])
        var big = [Float](repeating: 1, count: 11)
        r.write(&big, count: 11)
        #expect(r.overflows == 1)
        #expect(r.available == 0)
    }

    @Test("RT-02: skip keeps only the newest samples")
    func skip() {
        let r = SPSCRing(capacity: 100)
        var a = (0..<50).map(Float.init)
        r.write(&a, count: 50)
        #expect(r.skip(keepingNewest: 10) == 40)
        #expect(r.read().first == 40)
    }

    @Test("RT-03: 48 kHz stereo and 44.1 kHz → 16 kHz keeps length and pitch")
    func resample() throws {
        for rate in [48_000.0, 44_100.0] {
            let r = try #require(Resampler(inputRate: rate, channels: 2))
            let freq = 1000.0
            var out: [Float] = []
            let n = Int(rate)  // 1 s, in 10 ms blocks
            let block = Int(rate / 100)
            for start in stride(from: 0, to: n, by: block) {
                var inter = [Float](repeating: 0, count: block * 2)
                for i in 0..<block {
                    let v = Float(sin(2 * .pi * freq * Double(start + i) / rate))
                    inter[2 * i] = v
                    inter[2 * i + 1] = v
                }
                out += r.process(interleaved: inter)
            }
            #expect(abs(out.count - 16_000) < 160, "rate \(rate): \(out.count) samples")
            // Zero crossings ≈ 2 × 1000 per second.
            let crossings = zip(out.dropFirst(200), out.dropFirst(201)).filter { ($0 < 0) != ($1 < 0) }.count
            #expect(abs(crossings - 2000 * (out.count - 200) / 16_000) < 20)
            #expect(abs(Resampler.rms(Array(out.dropFirst(400))) - 0.707) < 0.02)
        }
    }

    @Test("CAP-03: stall triggers one rebuild, then backs off")
    func stall() {
        var w = CaptureWatchdog()
        var actions: [CaptureWatchdog.Action] = []
        for t in stride(from: 0.0, through: 40.0, by: 0.25) {
            let a = w.tick(now: t, written: 100, nonZero: true, somethingPlaying: true)
            if a != .none { actions.append(a) }
        }
        // first at 3 s, then 8 s later (+3 s stall), then 15 s later...
        #expect(actions.count >= 2 && actions.count <= 4)
        #expect(actions.allSatisfy { $0 == .rebuild })
    }

    @Test("CAP-03: no callbacks while no app plays sound is idle, not a stall")
    func idleIsNotStall() {
        var w = CaptureWatchdog()
        var actions: [CaptureWatchdog.Action] = []
        for t in stride(from: 0.0, through: 20.0, by: 0.25) {
            let a = w.tick(now: t, written: 0, nonZero: false, somethingPlaying: false)
            if a != .none { actions.append(a) }
        }
        #expect(actions.isEmpty)
        // a stall still counts once something plays
        var later: [CaptureWatchdog.Action] = []
        for t in stride(from: 20.25, through: 24.0, by: 0.25) {
            let a = w.tick(now: t, written: 0, nonZero: false, somethingPlaying: true)
            if a != .none { later.append(a) }
        }
        #expect(later == [.rebuild])
    }

    @Test("CAP-04: zeros while something plays are reported within 5 s, and recovery too")
    func silence() {
        var w = CaptureWatchdog()
        var written = 0
        var reported: Double?
        for t in stride(from: 0.0, through: 6.0, by: 0.25) {
            written += 100
            if w.tick(now: t, written: written, nonZero: false, somethingPlaying: true) == .reportSilent {
                reported = t
            }
        }
        #expect(reported != nil && reported! <= 5.25)
        #expect(w.tick(now: 6.5, written: written + 100, nonZero: true, somethingPlaying: true) == .recovered)
        var quiet = CaptureWatchdog()
        for t in stride(from: 0.0, through: 10.0, by: 0.25) {
            written += 100
            #expect(quiet.tick(now: t, written: written, nonZero: false, somethingPlaying: false) == .none)
        }
    }

    @Test("CAP-04: zeros after real sound (a paused video) are not reported")
    func pausedAfterSound() {
        var w = CaptureWatchdog()
        var written = 0
        for t in stride(from: 0.0, through: 2.0, by: 0.25) {
            written += 100
            #expect(w.tick(now: t, written: written, nonZero: true, somethingPlaying: true) == .none)
        }
        for t in stride(from: 2.25, through: 30.0, by: 0.25) {
            written += 100
            #expect(w.tick(now: t, written: written, nonZero: false, somethingPlaying: true) == .none)
        }
    }
}
