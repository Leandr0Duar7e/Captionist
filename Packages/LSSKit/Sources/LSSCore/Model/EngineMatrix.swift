import Foundation

/// Engine identifiers, independent of their implementations.
public enum SpeechEngineID: String, Sendable { case nemotronUnified, whisperKBMedium }
public enum TranslationEngineID: String, Sendable { case appleLowLatency, appleHighFidelity, miLMMT }

/// Everything that differs between speech engines, as data in one place (user review 11-22): the
/// window loop itself is shared (`WindowedSpeechEngine`), so these numbers are the only per-engine
/// behaviour.
public struct SpeechSetup: Equatable, Sendable {
    public let engine: SpeechEngineID
    /// Worst-case time from a word's end to its commit (s), for the unit cutter's budget.
    public let commitLag: Double
    public let stream: WindowedStream.Config
}

/// First-choice engines per language and pair, as data (ENGINES.md; D-38…D-40, D-47).
public enum EngineMatrix {
    /// Nemotron Unified (EN/PT): commit lag max 2.05 s; seam tolerance 0.16 s (2 encoder frames:
    /// Europarl-ST 7.36 → 7.05 % WER). KB-Whisper-medium (SV, D-50): Core ML fp16 encoder + 10 s windows
    /// decode in ~0.71 s (was ~1.0 s), WER 6.6 %, lag p50 2.2 s; budget 2.3 s (user 11-23): 3.7 words per
    /// unit, late subtitles ≤ 0.2 s. DTW times are coarser than encoder frames, so seam tolerance 0.3 s.
    public static func speech(for source: Language) -> SpeechSetup {
        switch source {
        case .english, .portugueseBR, .portuguesePT:
            SpeechSetup(
                engine: .nemotronUnified, commitLag: 2.1,
                stream: .init(window: 15, hop: 1, rightContext: 1, seamTolerance: 0.16))
        case .swedish:
            SpeechSetup(
                engine: .whisperKBMedium, commitLag: 2.3,
                stream: .init(window: 10, hop: 1, rightContext: 1, seamTolerance: 0.3))
        }
    }

    /// The translator for a pair and its fallback (used on deadline, error or runaway output only;
    /// nothing provisional is shown, D-31). Nil: same language, transcribe only.
    public static func translation(from source: Language, to target: Language) -> (
        commit: TranslationEngineID, fallback: TranslationEngineID?
    )? {
        if target.isSameLanguage(as: source) { return nil }
        // No context (research/19 E3, user decision 11-18). Apple's two modes can't pair (D-17).
        switch (source, target) {
        case (.portugueseBR, .english), (.portuguesePT, .english):
            return (.miLMMT, .appleLowLatency)  // +5.5 chrF over Apple on cut units
        case (_, .swedish): return (.miLMMT, nil)
        default: return (.appleHighFidelity, nil)  // EN/SV→pt-PT (European), SV→EN, EN→pt-BR
        }
    }
}
