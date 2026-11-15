import Foundation

/// Decides when capture is broken (CAP-03, CAP-04). Pure state machine; the clock is passed in.
public struct CaptureWatchdog: Sendable {
    public enum Action: Equatable, Sendable {
        case none
        /// No IOProc callbacks: tear down tap + aggregate + IOProc and build again.
        case rebuild
        /// Callbacks arrive but are all zeros while some app is playing, and no sound has been heard
        /// since capture started: likely no permission. Zeros after real sound are just a pause.
        case reportSilent
        /// Audio flows again after a silent report.
        case recovered
    }

    public var stallAfter: Double = 3
    public var silentAfter: Double = 5
    public var backoff: [Double] = [8, 15, 30, 60]

    private var lastProgressTime: Double?
    private var lastWritten = -1
    private var lastRebuild: Double = -.infinity
    private var rebuildsInARow = 0
    private var zerosSince: Double?
    private var reportedSilent = false
    /// Set on the first non-zero samples; a paused player keeps its output running and sends zeros.
    public private(set) var heardAudio = false

    /// - Parameter heardAudio: sound was already heard earlier in this app run (permission is proven).
    public init(heardAudio: Bool = false) { self.heardAudio = heardAudio }

    /// - Parameters:
    ///   - written: total samples the IOProc has written so far.
    ///   - nonZero: whether the newest samples contained any non-zero value.
    ///   - somethingPlaying: whether any process is running audio output.
    public mutating func tick(now: Double, written: Int, nonZero: Bool, somethingPlaying: Bool) -> Action {
        if written != lastWritten {
            lastWritten = written
            lastProgressTime = now
            rebuildsInARow = 0
        } else if !somethingPlaying {
            // A tap-only aggregate gets no callbacks while no app plays sound: that is idle, not a
            // stall (it caused a pointless rebuild 3 s after every start).
            lastProgressTime = now
        }
        let start = lastProgressTime ?? now
        if lastProgressTime == nil { lastProgressTime = now }

        if now - start >= stallAfter {
            let wait = rebuildsInARow == 0 ? 0 : backoff[min(rebuildsInARow - 1, backoff.count - 1)]
            if now - lastRebuild >= wait {
                lastRebuild = now
                rebuildsInARow += 1
                lastProgressTime = now
                return .rebuild
            }
            return .none
        }

        if nonZero { heardAudio = true }
        if nonZero || !somethingPlaying || heardAudio {
            zerosSince = nil
            if reportedSilent && nonZero {
                reportedSilent = false
                return .recovered
            }
            return .none
        }
        if zerosSince == nil { zerosSince = now }
        if !reportedSilent, let z = zerosSince, now - z >= silentAfter {
            reportedSilent = true
            return .reportSilent
        }
        return .none
    }
}
