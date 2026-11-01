import Foundation
import LSSCore
import LSSModels
import LSSSpeech
import LSSTranslation

/// Builds concrete engines from `EngineMatrix` and model paths. Shared by the app and lss-diagnose.
public struct EngineFactory: Sendable {
    public let registry: ModelRegistry

    public init(registry: ModelRegistry = ModelRegistry()) {
        self.registry = registry
    }

    public func speechEngine(for source: Language) throws -> any SpeechEngine {
        switch EngineMatrix.speech(for: source) {
        case .nemotron320:
            let dir: URL =
                switch try registry.nemotron() {
                case .own(let u), .reference(let u): u
                }
            return NemotronEngine(modelDir: dir, language: source)
        case .whisperKBSmall:
            return WhisperEngine(modelPath: registry.kbWhisperSmall, language: source)
        }
    }

    public func vad() -> any VoiceActivityDetector {
        SileroVAD(modelURL: registry.sileroVAD)
    }

    public func translationEngine(_ id: TranslationEngineID) -> any TranslationEngine {
        switch id {
        case .appleLowLatency: Self.appleLL
        case .appleHighFidelity: Self.appleHF
        case .miLMMT: MLXCache.shared.engine(.miLMMT, registry.miLMMT)
        case .translateGemma: MLXCache.shared.engine(.translateGemma, registry.translateGemma)
        }
    }

    public func translationPlan(from source: Language, to target: Language) throws -> TranslationPlan? {
        guard let ids = EngineMatrix.translation(from: source, to: target) else { return nil }
        return try TranslationPlan(commit: translationEngine(ids.commit), draft: ids.draft.map(translationEngine))
    }

    // Engines are reused so models and sessions stay warm across pair switches.
    private static let appleLL = AppleTranslationEngine(mode: .lowLatency)
    private static let appleHF = AppleTranslationEngine(mode: .highFidelity)
}

/// Keeps one instance per MLX model (one MLX process, one model resident per kind).
final class MLXCache: @unchecked Sendable {
    static let shared = MLXCache()
    private let lock = NSLock()
    private var engines: [MLXTranslationEngine.Kind: MLXTranslationEngine] = [:]

    func engine(_ kind: MLXTranslationEngine.Kind, _ dir: URL) -> MLXTranslationEngine {
        lock.withLock {
            if let e = engines[kind] { return e }
            let e = MLXTranslationEngine(kind: kind, directory: dir)
            engines[kind] = e
            return e
        }
    }
}
