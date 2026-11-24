import LSSCore
import Observation

/// What the overlay currently shows. Updated on the main actor at ≤15 Hz by the pipeline.
@MainActor
@Observable
public final class CaptionModel {
    public var state: CaptionState = .empty
    /// Short status shown instead of captions (e.g. "Warming up…"); nil hides it.
    public var status: String?
    public var fontSize: Double = 30
    /// v0.5 WP11: seconds until the delayed sound (and captions) start; nil hides it.
    public var countdown: Int?
    /// Text beside the countdown ("Sound and captions start in a moment", "Stopped").
    public var countdownLabel = "Sound and captions start in a moment"
    /// The player paused and the sound was cut: shown dimmed with a note.
    public var pausedNote: String?

    public init() {}
}
