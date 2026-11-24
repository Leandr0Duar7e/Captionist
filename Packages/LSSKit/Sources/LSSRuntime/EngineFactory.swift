import Foundation
import LSSCore
import LSSModels
import LSSSpeech
import LSSTranslation
import os

/// Builds concrete engines from `EngineMatrix` and model paths. Shared by the app and lss-diagnose.
public struct EngineFactory: Sendable {
    public let registry: ModelRegistry

    public init(registry: ModelRegistry) {
        self.registry = registry
    }

    public init() throws {
        registry = try ModelRegistry()
    }

    /// The model each engine needs (the one mapping, used by verification and construction).
    static func model(_ engine: SpeechEngineID) -> ModelRegistry.ModelID {
        switch engine {
        case .nemotronUnified: .nemotronUnified
        case .whisperKBMedium: .kbWhisperMedium
        }
    }

    static func model(_ engine: TranslationEngineID) -> ModelRegistry.ModelID? {
        switch engine {
        case .miLMMT: .miLMMT
        case .appleLowLatency, .appleHighFidelity: nil  // system-managed
        }
    }

    /// Models a source/target selection needs; verify them (off the main actor) before building engines (S1).
    public static func requiredModels(source: Language, target: Language?) -> [ModelRegistry.ModelID] {
        var ids: [ModelRegistry.ModelID] = [.sileroVAD, model(EngineMatrix.speech(for: source).engine)]
        if let target, let pair = EngineMatrix.translation(from: source, to: target) {
            ids += ([pair.commit] + [pair.fallback].compactMap { $0 }).compactMap(model)
        }
        return ids
    }

    /// The speech engine for a language: always the shared `WindowedSpeechEngine` (same window loop,
    /// clock and commit for every language) around the model's decoder, with the matrix's settings.
    public func speechEngine(for source: Language) throws -> any SpeechEngine {
        let setup = EngineMatrix.speech(for: source)
        let decoder: any WindowDecoder =
            switch setup.engine {
            case .nemotronUnified:
                NemotronUnifiedDecoder(
                    modelDir: try registry.nemotronUnified(), language: source, windowSeconds: setup.stream.window)
            case .whisperKBMedium:
                WhisperDecoder(modelPath: try registry.kbWhisperMedium(), language: source)
            }
        return WindowedSpeechEngine(decoder: decoder, config: setup.stream)
    }

    public func vad() throws -> any VoiceActivityDetector {
        try SileroVAD(modelURL: registry.sileroVAD())
    }

    public func translationEngine(_ id: TranslationEngineID) throws -> any TranslationEngine {
        switch id {
        case .appleLowLatency: Self.appleLL
        case .appleHighFidelity: Self.appleHF
        case .miLMMT: try MLXCache.shared.miLMMT(registry.miLMMT())
        }
    }

    public func translationPlan(from source: Language, to target: Language) throws -> TranslationPlan? {
        guard let ids = EngineMatrix.translation(from: source, to: target) else { return nil }
        return try TranslationPlan(commit: translationEngine(ids.commit), fallback: ids.fallback.map(translationEngine))
    }

    /// Prepares translation for a pair: builds the plan and warms both engines (D-19). Shared by the
    /// app and lss-diagnose, so they start sessions the same way.
    public func preparedPlan(from source: Language, to target: Language) async throws -> TranslationPlan? {
        guard let plan = try translationPlan(from: source, to: target) else { return nil }
        try await plan.commit.prepare(from: source, to: target)
        try await plan.fallback?.prepare(from: source, to: target)
        return plan
    }

    // Engines are reused so models and sessions stay warm across pair switches.
    private static let appleLL = AppleTranslationEngine(mode: .lowLatency)
    private static let appleHF = AppleTranslationEngine(mode: .highFidelity)
}

/// One MiLMMT instance for the process (one MLX model resident, D-17).
final class MLXCache: Sendable {
    static let shared = MLXCache()
    private let engine = OSAllocatedUnfairLock<MLXTranslationEngine?>(initialState: nil)

    func miLMMT(_ dir: URL) -> MLXTranslationEngine {
        engine.withLock { e in
            if let e { return e }
            let new = MLXTranslationEngine(directory: dir)
            e = new
            return new
        }
    }
}
