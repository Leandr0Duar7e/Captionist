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

    public init() {}
}
