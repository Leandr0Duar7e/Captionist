import Foundation

/// The one error type every engine throws (speech, VAD, translation), so failures read the same in
/// the app and in lss-diagnose instead of ad-hoc NSError domains and codes.
public enum EngineError: Error, LocalizedError, Equatable, Sendable {
    /// Used before `load()` finished.
    case notLoaded(engine: String)
    /// Model files could not be opened.
    case modelLoad(engine: String, detail: String)
    /// A sidecar file (config.json, vocab.json, languages.json) is missing, malformed or out of range.
    case badConfig(engine: String, detail: String)
    case unsupportedLanguage(engine: String, Language)
    /// The runtime failed while running the model (Core ML, whisper.cpp).
    case inference(engine: String, detail: String)
    /// A model output the engine needs was not produced.
    case missingOutput(engine: String, name: String)

    public var errorDescription: String? {
        switch self {
        case .notLoaded(let e): "\(e): not loaded"
        case .modelLoad(let e, let d): "\(e): cannot load the model (\(d))"
        case .badConfig(let e, let d): "\(e): bad model configuration (\(d))"
        case .unsupportedLanguage(let e, let l): "\(e): \(l.displayName) is not supported"
        case .inference(let e, let d): "\(e): inference failed (\(d))"
        case .missingOutput(let e, let n): "\(e): model output \(n) missing"
        }
    }
}
