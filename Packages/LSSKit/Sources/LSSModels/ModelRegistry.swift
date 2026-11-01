import Foundation
import LSSCore
import os

/// Where the models live, what they must contain, and which ones were checked this launch (S1, S2).
///
/// v0.1 loads models in place from `bench/models` (no downloader yet). Paths are handed out only
/// for models verified against the bundled `models.json` during this process lifetime, so every
/// launch re-hashes what it uses, and no engine parses unverified bytes.
public final class ModelRegistry: Sendable {
    public enum ModelID: String, Sendable, CaseIterable {
        case nemotron320 = "nemotron320"
        case sileroVAD = "silero-vad"
        case kbWhisperSmall = "kb-whisper-small"
        case miLMMT = "milmmt-46-1b"
        case translateGemma = "translategemma-4b"
    }

    public enum RegistryError: Error, CustomStringConvertible {
        case catalogMissing
        case notInCatalog(String)
        case notVerified(String)

        public var description: String {
            switch self {
            case .catalogMissing: "models.json missing from the app"
            case .notInCatalog(let id): "\(id) is not in models.json"
            case .notVerified(let id): "\(id) was not verified"
            }
        }
    }

    public let root: URL
    public let catalog: ModelCatalog
    private let verified = OSAllocatedUnfairLock(initialState: Set<ModelID>())
    private static let log = Logger(subsystem: "lss", category: "models")

    public init(root: URL, catalog: ModelCatalog) {
        self.root = root
        self.catalog = catalog
    }

    /// The app's default: `models.json` from the signed bundle and the root from `LSSModelsDir` (Info.plist).
    /// Falls back to the checkout this file was compiled from, for lss-diagnose and tests.
    public convenience init() throws {
        guard let catalogURL = Self.catalogURL else { throw RegistryError.catalogMissing }
        try self.init(root: Self.defaultRoot, catalog: ModelCatalog.load(from: catalogURL))
    }

    /// The signed bundle's copy. Only command-line tools (no bundle id: lss-diagnose) and DEBUG builds
    /// fall back to the source tree, preferring the generated copy that carries this machine's pins.
    static var catalogURL: URL? {
        if let url = Bundle.main.url(forResource: "models", withExtension: "json") { return url }
        var allowFallback = Bundle.main.bundleIdentifier == nil
        #if DEBUG
            allowFallback = true
        #endif
        guard allowFallback else { return nil }
        return ["App/Generated/models.json", "App/LocalSoundSubtitles/models.json"]
            .map { projectRoot.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static var defaultRoot: URL {
        #if DEBUG
            if let env = ProcessInfo.processInfo.environment["LSS_MODELS_ROOT"] { return URL(fileURLWithPath: env) }
        #endif
        if let dir = Bundle.main.object(forInfoDictionaryKey: "LSSModelsDir") as? String, !dir.isEmpty,
            !dir.hasPrefix("$(")
        {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        return projectRoot.appendingPathComponent("bench/models")
    }

    /// Project checkout this file was compiled from (dev builds and lss-diagnose).
    public static var projectRoot: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }  // Sources/LSSModels/ModelRegistry.swift → repo root
        return url
    }

    // MARK: Verification

    /// Hashes the given models unless already verified this launch. Run it off the main actor.
    public func verify(_ ids: [ModelID]) throws {
        for id in ids where !isVerified(id) {
            guard let entry = catalog.entry(id.rawValue) else { throw RegistryError.notInCatalog(id.rawValue) }
            let t0 = ContinuousClock.now
            try ModelIntegrity.verify(entry, root: root)
            verified.withLock { _ = $0.insert(id) }
            let ms = Int((ContinuousClock.now - t0).milliseconds)
            Self.log.info("verified \(id.rawValue, privacy: .public) in \(ms, privacy: .public) ms")
        }
    }

    public func isVerified(_ id: ModelID) -> Bool { verified.withLock { $0.contains(id) } }

    /// Folder (or file) of a verified model; throws if it was not verified this launch.
    public func url(_ id: ModelID) throws -> URL {
        guard isVerified(id) else { throw RegistryError.notVerified(id.rawValue) }
        guard let entry = catalog.entry(id.rawValue) else { throw RegistryError.notInCatalog(id.rawValue) }
        return root.appendingPathComponent(entry.path, isDirectory: true)
    }

    // MARK: Paths (verified only)

    public func nemotron() throws -> URL { try url(.nemotron320) }
    public func sileroVAD() throws -> URL { try url(.sileroVAD).appendingPathComponent("silero_vad.mlmodelc") }
    public func kbWhisperSmall() throws -> URL {
        try url(.kbWhisperSmall).appendingPathComponent("ggml-model-q5_0.bin")
    }
    public func miLMMT() throws -> URL { try url(.miLMMT) }
    public func translateGemma() throws -> URL { try url(.translateGemma) }
}
