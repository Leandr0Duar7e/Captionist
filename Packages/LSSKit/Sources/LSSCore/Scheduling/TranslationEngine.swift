import Foundation

/// Where an engine runs. Two Apple Translation modes must never be in flight at once,
/// and only one MLX model generates at a time (D-17, LAT-02, LAT-06).
public enum EngineHardware: Equatable, Sendable {
    case appleTranslation
    case mlxGPU
    case other
}

/// A text translator behind one protocol (ARCHITECTURE §2, LSSTranslation).
public protocol TranslationEngine: Sendable {
    var id: String { get }
    var hardware: EngineHardware { get }
    /// Loads models / sessions for the pair and runs one dummy translation (D-19).
    func prepare(from source: Language, to target: Language) async throws
    func translate(_ text: String, from source: Language, to target: Language) async throws -> String
}

public enum TranslationPlanError: Error, Equatable {
    case twoAppleModes
}

/// Which engine translates each block, and which one stands in when it is too slow or fails (D-31:
/// nothing provisional is shown, so the second engine is only a fallback).
public struct TranslationPlan: Sendable {
    public var commit: any TranslationEngine
    /// Fallback on deadline, error or runaway output.
    public var draft: (any TranslationEngine)?

    public init(commit: any TranslationEngine, draft: (any TranslationEngine)? = nil) throws {
        if let draft, draft.id != commit.id,
            draft.hardware == .appleTranslation, commit.hardware == .appleTranslation
        {
            throw TranslationPlanError.twoAppleModes
        }
        self.commit = commit
        self.draft = (draft?.id == commit.id) ? nil : draft
    }

    public var isSplit: Bool { draft != nil }
}
