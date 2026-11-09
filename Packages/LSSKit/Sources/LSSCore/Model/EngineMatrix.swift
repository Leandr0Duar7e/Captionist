import Foundation

/// Engine identifiers, independent of their implementations.
public enum SpeechEngineID: String, Sendable { case nemotron320, whisperKBSmall }
public enum TranslationEngineID: String, Sendable { case appleLowLatency, appleHighFidelity, miLMMT, translateGemma }

/// First-choice engines per language and pair, as data (ENGINES.md, D-14..D-17).
public enum EngineMatrix {
    public static func speech(for source: Language) -> SpeechEngineID {
        source == .swedish ? .whisperKBSmall : .nemotron320
    }

    /// (commit, draft). A nil draft means the commit engine also drafts.
    public static func translation(from source: Language, to target: Language) -> (
        commit: TranslationEngineID, draft: TranslationEngineID?
    )? {
        if target.isSameLanguage(as: source) { return nil }
        switch (source.baseCode, target) {
        case ("en", .portuguesePT): return (.appleHighFidelity, .miLMMT)  // D-33 (was TranslateGemma)
        case ("en", .portugueseBR): return (.appleLowLatency, nil)
        case ("pt", .english): return (.appleLowLatency, nil)
        case ("sv", .portuguesePT), ("sv", .portugueseBR): return (.appleHighFidelity, .miLMMT)
        case ("sv", .english): return (.miLMMT, nil)
        case (_, .swedish): return (.miLMMT, nil)
        default: return (.appleHighFidelity, nil)
        }
    }
}
