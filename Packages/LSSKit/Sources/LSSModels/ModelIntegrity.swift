import CryptoKit
import Foundation

/// Expected model files, bundled into the signed app as `models.json` (S1).
/// Generated from `bench/models/MANIFEST.json` by `scripts/gen-models-json.py`.
public struct ModelCatalog: Codable, Sendable {
    public struct FileInfo: Codable, Sendable, Equatable {
        public var sha256: String?
        public var size: Int?
        /// Apple's coremlc stamps each compile into `coremldata.bin`: must exist, contents not compared.
        public var compileStamp: Bool?

        public init(sha256: String? = nil, size: Int? = nil, compileStamp: Bool? = nil) {
            self.sha256 = sha256
            self.size = size
            self.compileStamp = compileStamp
        }
    }

    public struct Entry: Codable, Sendable {
        public var id: String
        /// Folder relative to the models root.
        public var path: String
        public var files: [String: FileInfo]
        /// Sub-folders that may be absent as a whole; if present, every listed file in them is checked.
        public var optionalDirs: [String]?

        public init(id: String, path: String, files: [String: FileInfo], optionalDirs: [String]? = nil) {
            self.id = id
            self.path = path
            self.files = files
            self.optionalDirs = optionalDirs
        }
    }

    public var models: [Entry]

    public init(models: [Entry]) { self.models = models }

    public static func load(from url: URL) throws -> ModelCatalog {
        try JSONDecoder().decode(ModelCatalog.self, from: Data(contentsOf: url))
    }

    public func entry(_ id: String) -> Entry? { models.first { $0.id == id } }
}

/// Checks a model folder against its catalog entry before any engine opens it (S1, S2).
public enum ModelIntegrity {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case missing(model: String, file: String)
        case changed(model: String, file: String)
        case unexpectedFile(model: String, file: String)
        case notRegularFile(model: String, file: String)
        case formatNotAllowed(model: String, file: String)
        case remoteCode(model: String, file: String)

        public var model: String {
            switch self {
            case .missing(let m, _), .changed(let m, _), .unexpectedFile(let m, _), .notRegularFile(let m, _),
                .formatNotAllowed(let m, _), .remoteCode(let m, _):
                m
            }
        }

        public var description: String {
            switch self {
            case .missing(let m, let f): "\(m): missing \(f)"
            case .changed(let m, let f): "\(m): \(f) does not match its expected hash"
            case .unexpectedFile(let m, let f): "\(m): unexpected file \(f)"
            case .notRegularFile(let m, let f): "\(m): \(f) is not a regular file"
            case .formatNotAllowed(let m, let f): "\(m): file format not allowed: \(f)"
            case .remoteCode(let m, let f): "\(m): \(f) asks for remote code"
            }
        }
    }

    /// Files that may sit in a model folder without being listed (never loaded by any engine).
    static let ignoredNames: Set<String> = ["README.md", ".DS_Store", ".gitattributes"]
    static let ignoredDirs: Set<String> = [".cache"]
    /// `coremldata.bin` is the one unhashed file Core ML parses; keep it tiny (ours are 243 B–1.2 KB).
    static let compileStampMaxBytes = 64 << 10

    /// S2: never pickle, Python, GGUF or native code.
    static let deniedExtensions: Set<String> = [
        "pt", "pth", "pkl", "pickle", "nemo", "py", "pyc", "gguf", "dylib", "so",
    ]
    static let allowedExtensions: Set<String> = ["mil", "bin", "safetensors", "json", "jinja", "model"]

    /// Verifies every listed file (size + SHA-256), rejects unlisted, symlinked or disallowed files.
    public static func verify(_ entry: ModelCatalog.Entry, root: URL) throws {
        let dir = root.appendingPathComponent(entry.path, isDirectory: true)
        let id = entry.id
        let (onDisk, dirsOnDisk) = try walk(dir, model: id)

        // Optional sub-folders that are absent drop out of the expected set.
        var expected = entry.files
        for opt in entry.optionalDirs ?? [] where !dirsOnDisk.contains(opt) {
            expected = expected.filter { !$0.key.hasPrefix(opt + "/") }
        }
        for rel in expected.keys.sorted() {
            try checkFormat(rel, model: id)
        }
        // Unlisted files or folders: an engine could pick them up (MLX loads every *.safetensors in its
        // folder; whisper.cpp loads <model>-encoder.mlmodelc by name).
        for rel in onDisk.sorted() where expected[rel] == nil {
            throw Failure.unexpectedFile(model: id, file: rel)
        }
        let expectedDirs = Set(expected.keys.flatMap(parentDirs))
        for rel in dirsOnDisk.sorted() where !expectedDirs.contains(rel) {
            throw Failure.unexpectedFile(model: id, file: rel + "/")
        }
        for (rel, info) in expected.sorted(by: { $0.key < $1.key }) {
            let url = dir.appendingPathComponent(rel)
            var st = stat()
            guard lstat(url.path, &st) == 0 else { throw Failure.missing(model: id, file: rel) }
            guard (st.st_mode & S_IFMT) == S_IFREG else { throw Failure.notRegularFile(model: id, file: rel) }
            if info.compileStamp == true {
                guard Int(st.st_size) <= compileStampMaxBytes else { throw Failure.changed(model: id, file: rel) }
                continue
            }
            guard let want = info.sha256, let size = info.size, Int(st.st_size) == size,
                try sha256(of: url) == want
            else { throw Failure.changed(model: id, file: rel) }
            if rel.hasSuffix(".json") { try checkNoRemoteCode(url, rel: rel, model: id) }
        }
    }

    /// "a/b/c.bin" → ["a", "a/b"]
    static func parentDirs(_ rel: String) -> [String] {
        let parts = rel.split(separator: "/").dropLast()
        return parts.indices.map { parts[...$0].joined(separator: "/") }
    }

    static func checkFormat(_ rel: String, model: String) throws {
        let name = (rel as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        if deniedExtensions.contains(ext) || name == "pytorch_model.bin" || !allowedExtensions.contains(ext) {
            throw Failure.formatNotAllowed(model: model, file: rel)
        }
    }

    /// Hugging Face configs can point at Python classes to download and run (`auto_map`).
    static func checkNoRemoteCode(_ url: URL, rel: String, model: String) throws {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if text.contains("\"auto_map\"") || text.contains("trust_remote_code") {
            throw Failure.remoteCode(model: model, file: rel)
        }
    }

    /// Every non-directory entry (files, symlinks, anything else) and every real sub-folder under `dir`,
    /// as relative paths. Uses lstat and never follows symlinks; ignored names and `.cache/` are skipped.
    static func walk(_ dir: URL, model: String) throws -> (files: Set<String>, dirs: Set<String>) {
        var st = stat()
        guard lstat(dir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw Failure.missing(model: model, file: ".")
        }
        var files = Set<String>()
        var dirs = Set<String>()
        var pending = [""]
        let fm = FileManager.default
        while let rel = pending.popLast() {
            let abs = rel.isEmpty ? dir.path : dir.path + "/" + rel
            for name in try fm.contentsOfDirectory(atPath: abs) {
                let child = rel.isEmpty ? name : rel + "/" + name
                var cst = stat()
                guard lstat(abs + "/" + name, &cst) == 0 else { throw Failure.missing(model: model, file: child) }
                if (cst.st_mode & S_IFMT) == S_IFDIR {
                    if ignoredDirs.contains(name) { continue }
                    dirs.insert(child)
                    pending.append(child)
                } else if !ignoredNames.contains(name) {
                    files.insert(child)
                }
            }
        }
        return (files, dirs)
    }

    public static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let more: Bool = try autoreleasepool {
                guard let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty else { return false }
                hasher.update(data: chunk)
                return true
            }
            if !more { break }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
