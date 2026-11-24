import Foundation

/// Head-start mode: decides when the delayed playback is broken although callbacks still arrive
/// (user test 11-24: after Bluetooth headphones connected, the app played silence until restarted).
/// Broken = for `after` seconds, nearly every frame the device asked for had captured sound that the
/// timing could not reach (`DelayLine.health`). Pure state machine; the clock is passed in.
public struct PlaybackHealth: Sendable {
    /// Seconds of broken playback before a rebuild.
    public var after: Double = 1.5
    /// At most one rebuild per this many seconds, so a device that never recovers cannot loop.
    public var minInterval: Double = 10

    private var last: (read: Int, missed: Int)?
    private var brokenSince: Double?
    private var lastRebuild = -Double.infinity

    public init() {}

    /// - Parameters: the delay line's running totals (`DelayLine.health`). Returns true to rebuild.
    public mutating func tick(now: Double, read: Int, missed: Int) -> Bool {
        defer { last = (read, missed) }
        guard let last else { return false }
        let r = read - last.read
        let m = missed - last.missed
        // No reads (a stall, handled by CaptureWatchdog) or a new delay line (totals restarted).
        guard r > 0, m >= 0 else {
            brokenSince = nil
            return false
        }
        if Double(m) >= 0.9 * Double(r) {
            if brokenSince == nil { brokenSince = now }
        } else {
            brokenSince = nil
        }
        guard let since = brokenSince, now - since >= after, now - lastRebuild >= minInterval else { return false }
        lastRebuild = now
        brokenSince = nil
        return true
    }
}
