import Foundation
import Synchronization

/// Head-start playback (D-34): keeps the last few seconds of captured sound and plays each frame
/// `delay` seconds after it was captured, aligned by host time, so picture (held back by players)
/// and sound stay in sync. Used only on the realtime IO thread, except `setGain`.
///
/// Realtime rules (RT-01): no allocation, no locks, no logging in `write`/`read`.
/// S7: audio lives only in this fixed buffer in memory, about `delay` + 2 s, zeroed on deinit
/// (when the capture stops or pauses); it is never written anywhere else.
public final class DelayLine: @unchecked Sendable {
    public let delay: Double
    public let sampleRate: Double
    private let capacity: Int  // frames
    private let buffer: UnsafeMutablePointer<Float>  // interleaved stereo
    private var written = 0  // frames written since start
    private var lastInTime = 0.0  // host time (s) of the first frame of the latest input
    private var lastInIndex = 0  // frame index of that frame
    private var readPos = -1.0  // next frame to play; < 0 until the first output
    private let gainBits = Atomic<UInt32>(Float(1).bitPattern)
    /// Frames written so far, published for `cut()` (any thread).
    private let writtenShared = Atomic<Int>(0)
    /// Frames before this index play as silence (v0.5 WP11: sound stops at once when the player pauses).
    private let cutBefore = Atomic<Int>(0)
    /// Frames asked for so far, and those of them that should have played but could not: captured
    /// sound exists but the timestamps point outside it, or the host time was invalid. Read by the
    /// capture's playback check (`PlaybackHealth`), any thread.
    private let readCount = Atomic<Int>(0)
    private let missedCount = Atomic<Int>(0)
    /// Where the last read pointed, relative to the newest captured frame (frames), for the log.
    private let lastOffset = Atomic<Int>(0)

    /// Count of times playback jumped to stay aligned (more than `maxError` off).
    public private(set) var resyncs = 0
    /// Jump when playback is this far from where it should be (5 ms).
    public let maxError: Double

    public init(delay: Double, sampleRate: Double, maxError: Double = 0.005) {
        // Never trap on a bad property read: a zero or invalid rate or delay falls back to sane values.
        let rate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48_000
        let delay = delay.isFinite && delay >= 0 && delay < 10 ? delay : HeadStart.delaySeconds
        self.delay = delay
        self.sampleRate = rate
        self.maxError = maxError
        capacity = max(1, Int((delay + 2) * rate))
        buffer = .allocate(capacity: capacity * 2)
        buffer.initialize(repeating: 0, count: capacity * 2)
    }

    deinit {
        buffer.update(repeating: 0, count: capacity * 2)
        buffer.deallocate()
    }

    /// Playback gain: 0 when the delay device is muted, else 1 (the volume is set on the real
    /// device itself). Any thread.
    public func setGain(_ g: Float) { gainBits.store(max(0, min(1, g)).bitPattern, ordering: .relaxed) }

    /// Drops everything captured so far that is still waiting to be heard: from now on only frames
    /// captured after this call play. Any thread; lock-free.
    public func cut() { cutBefore.store(writtenShared.load(ordering: .acquiring), ordering: .releasing) }

    /// Counters for the playback check: frames read, frames missed, and how far the last read was
    /// from the newest captured frame (seconds; negative = in the past, as it should be).
    public var health: (read: Int, missed: Int, offset: Double) {
        let offset = Double(lastOffset.load(ordering: .relaxed)) / sampleRate
        return (readCount.load(ordering: .relaxed), missedCount.load(ordering: .relaxed), offset)
    }

    /// The IOProc could not play `frames` (no valid host time): counts as missed once sound exists.
    public func noteUnplayable(frames: Int) {
        guard frames > 0 else { return }
        readCount.wrappingAdd(frames, ordering: .relaxed)
        if written > 0 { missedCount.wrappingAdd(frames, ordering: .relaxed) }
    }

    /// Captured frames. `hostTime`: when the first frame was captured (seconds).
    public func write(_ data: UnsafePointer<Float>, frames: Int, channels: Int, hostTime: Double) {
        guard channels > 0, frames > 0 else { return }
        lastInTime = hostTime
        lastInIndex = written
        for i in 0..<frames {
            let w = (written % capacity) * 2
            let l = data[i * channels]
            buffer[w] = l
            buffer[w + 1] = channels > 1 ? data[i * channels + 1] : l
            written += 1
        }
        writtenShared.store(written, ordering: .releasing)
    }

    /// Fills `out` with the frames to be heard starting at `heardTime` (seconds, host clock):
    /// the frames captured at `heardTime - delay`. Silence where nothing was captured yet.
    public func read(into out: UnsafeMutablePointer<Float>, frames: Int, channels: Int, heardTime: Double) {
        guard channels > 0, frames > 0 else { return }
        let target = Double(lastInIndex) + (heardTime - delay - lastInTime) * sampleRate
        // The IOProc must never trap (a crash would leave the Mac silent): Int(Double) traps on
        // NaN, infinity and overflow, so play silence for a bad timestamp and keep readPos bounded.
        guard target.isFinite, abs(target) < 1e15 else {
            for i in 0..<(frames * channels) { out[i] = 0 }
            noteUnplayable(frames: frames)
            return
        }
        if readPos < 0 || abs(readPos - target) > maxError * sampleRate {
            if readPos >= 0 { resyncs += 1 }
            readPos = target
        }
        let gain = Float(bitPattern: gainBits.load(ordering: .relaxed))
        let firstAudible = cutBefore.load(ordering: .acquiring)
        let start = Int(readPos.rounded())  // nearest: avoids 199.9999 -> 199
        var missed = 0
        for i in 0..<frames {
            let idx = start + i
            var l: Float = 0
            var r: Float = 0
            if idx >= firstAudible, idx >= 0, idx < written, written - idx < capacity {
                let k = (idx % capacity) * 2
                l = buffer[k] * gain
                r = buffer[k + 1] * gain
            } else if written > 0, idx >= written || written - idx >= capacity {
                missed += 1  // sound was captured, but the timing points past it or too far back
            }
            out[i * channels] = l
            if channels > 1 {
                out[i * channels + 1] = r
                for c in 2..<channels { out[i * channels + c] = 0 }
            }
        }
        readPos += Double(frames)
        readCount.wrappingAdd(frames, ordering: .relaxed)
        if missed > 0 { missedCount.wrappingAdd(missed, ordering: .relaxed) }
        lastOffset.store(start - written, ordering: .relaxed)
    }
}
