import CryptoKit
import Foundation
import os

/// Where the models live and which ones may be loaded (D-03, D-23, MODEL-02).
///
/// v0.1 loads models in place from `bench/models` (no downloader yet). The root can be overridden
/// with the `LSS_MODELS_ROOT` environment variable or the `modelsRoot` user default.
public struct ModelRegistry: Sendable {
    public let root: URL

    public init(root: URL? = nil) {
        if let root {
            self.root = root
        } else if let env = ProcessInfo.processInfo.environment["LSS_MODELS_ROOT"] {
            self.root = URL(fileURLWithPath: env)
        } else if let saved = UserDefaults.standard.string(forKey: "modelsRoot") {
            self.root = URL(fileURLWithPath: saved)
        } else {
            self.root = Self.projectRoot.appendingPathComponent("bench/models")
        }
    }

    /// Project checkout this file was compiled from (dev builds only).
    public static var projectRoot: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }  // Sources/LSSModels/ModelRegistry.swift → repo root
        return url
    }

    // MARK: Paths

    /// Our own Nemotron 320 conversion (D-03).
    public var nemotronOwn: URL { root.appendingPathComponent("coreml/nemotron320-lss") }
    /// Bench reference conversion: dev-only stand-in, hash-checked (D-23).
    public var nemotronReference: URL { root.appendingPathComponent("coreml/nemotron320-aufklarer") }
    public var sileroVAD: URL { root.appendingPathComponent("coreml/silero-vad-v6.2.3-lss/silero_vad.mlmodelc") }
    public var kbWhisperSmall: URL { root.appendingPathComponent("whispercpp/kb-whisper-small/ggml-model-q5_0.bin") }
    public var miLMMT: URL { root.appendingPathComponent("mlx/MiLMMT-46-1B-8bit") }
    public var translateGemma: URL { root.appendingPathComponent("mlx/translategemma-4b-4bit") }

    public enum NemotronChoice: Sendable, Equatable {
        case own(URL)
        case reference(URL)
    }

    public enum RegistryError: Error, CustomStringConvertible {
        case missing(String)
        case hashMismatch(String)
        case notAllowed(String)

        public var description: String {
            switch self {
            case .missing(let s): "model missing: \(s)"
            case .hashMismatch(let s): "model hash mismatch: \(s)"
            case .notAllowed(let s): "model not allowed in this build: \(s)"
            }
        }
    }

    /// Our conversion if present; otherwise, in DEBUG builds only, the hash-verified reference (D-23).
    public func nemotron() throws -> NemotronChoice {
        let fm = FileManager.default
        if fm.fileExists(atPath: nemotronOwn.appendingPathComponent("encoder.mlmodelc").path) {
            return .own(nemotronOwn)
        }
        guard Self.devReferenceAllowed else {
            throw RegistryError.notAllowed("Nemotron reference conversion (D-23)")
        }
        let manifest = root.appendingPathComponent("coreml/nemotron320-aufklarer.sha256")
        try Self.verify(manifest: manifest, in: nemotronReference)
        return .reference(nemotronReference)
    }

    /// DEBUG builds, or an explicit `LSS_DEV_NEMOTRON_REFERENCE=1` for optimized dev runs (D-23).
    public static var devReferenceAllowed: Bool {
        #if DEBUG
            return true
        #else
            return ProcessInfo.processInfo.environment["LSS_DEV_NEMOTRON_REFERENCE"] == "1"
        #endif
    }

    // MARK: Verification

    private static let log = Logger(subsystem: "lss", category: "models")

    /// Checks every file listed in a `shasum -a 256` manifest. Results are cached per file
    /// size + modification date, so later launches skip the hashing.
    public static func verify(manifest: URL, in dir: URL) throws {
        guard let text = try? String(contentsOf: manifest, encoding: .utf8) else {
            throw RegistryError.missing(manifest.path)
        }
        let cacheKey = "verified:" + dir.path
        let fingerprint = try fingerprintOf(text: text, dir: dir)
        if UserDefaults.standard.string(forKey: cacheKey) == fingerprint { return }
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let expected = String(parts[0])
            let rel = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " *"))
            let file = dir.appendingPathComponent(rel)
            guard let got = try? sha256(of: file) else { throw RegistryError.missing(file.path) }
            if got != expected { throw RegistryError.hashMismatch(rel) }
        }
        UserDefaults.standard.set(fingerprint, forKey: cacheKey)
        log.info("verified \(dir.lastPathComponent, privacy: .public)")
    }

    private static func fingerprintOf(text: String, dir: URL) throws -> String {
        var s = text
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let rel = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " *"))
            let attrs = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(rel).path)
            s += "\(rel):\(attrs?[.size] ?? 0):\((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)\n"
        }
        return SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
