import CryptoKit
import Foundation
import Testing

@testable import LSSModels

/// A temporary model folder plus its catalog entry, built from file contents.
struct Fixture {
    let root: URL
    var entry: ModelCatalog.Entry

    init(_ files: [String: String], stamps: [String] = [], optionalDirs: [String]? = nil) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lss-mi-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("m")
        var infos: [String: ModelCatalog.FileInfo] = [:]
        for (rel, text) in files {
            try Self.write(text, to: dir.appendingPathComponent(rel))
            let data = Data(text.utf8)
            infos[rel] =
                stamps.contains(rel)
                ? .init(compileStamp: true)
                : .init(sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), size: data.count)
        }
        entry = .init(id: "test", path: "m", files: infos, optionalDirs: optionalDirs)
    }

    static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func url(_ rel: String) -> URL { root.appendingPathComponent("m").appendingPathComponent(rel) }
    func verify() throws { try ModelIntegrity.verify(entry, root: root) }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

func failure(_ f: Fixture) -> ModelIntegrity.Failure? {
    do {
        try f.verify()
        return nil
    } catch let e as ModelIntegrity.Failure {
        return e
    } catch {
        return nil
    }
}

@Suite("SEC-01: models match their bundled hashes")
struct HashTests {
    let files = [
        "config.json": #"{"a":1}"#, "model.safetensors": "weights",
        "enc.mlmodelc/model.mil": "mil", "enc.mlmodelc/coremldata.bin": "stamp",
    ]

    @Test("An unchanged model passes")
    func passes() throws {
        let f = try Fixture(files, stamps: ["enc.mlmodelc/coremldata.bin"])
        defer { f.cleanup() }
        try f.verify()
    }

    @Test("One changed byte fails")
    func changedByte() throws {
        let f = try Fixture(files)
        defer { f.cleanup() }
        try Fixture.write("weightz", to: f.url("model.safetensors"))
        #expect(failure(f) == .changed(model: "test", file: "model.safetensors"))
    }

    @Test("A different size fails")
    func changedSize() throws {
        let f = try Fixture(files)
        defer { f.cleanup() }
        try Fixture.write("weights+", to: f.url("model.safetensors"))
        #expect(failure(f) == .changed(model: "test", file: "model.safetensors"))
    }

    @Test("A missing file fails")
    func missing() throws {
        let f = try Fixture(files)
        defer { f.cleanup() }
        try FileManager.default.removeItem(at: f.url("config.json"))
        #expect(failure(f) == .missing(model: "test", file: "config.json"))
    }

    @Test("An extra weights file fails (MLX would load it)")
    func extraFile() throws {
        let f = try Fixture(files)
        defer { f.cleanup() }
        try Fixture.write("evil", to: f.url("extra.safetensors"))
        #expect(failure(f) == .unexpectedFile(model: "test", file: "extra.safetensors"))
    }

    @Test("An extra folder fails; README.md and .cache are ignored")
    func extraFolder() throws {
        let f = try Fixture(files)
        defer { f.cleanup() }
        try Fixture.write("readme", to: f.url("README.md"))
        try Fixture.write("lock", to: f.url(".cache/huggingface/x.lock"))
        try f.verify()
        try FileManager.default.createDirectory(at: f.url("other.mlmodelc"), withIntermediateDirectories: true)
        #expect(failure(f) == .unexpectedFile(model: "test", file: "other.mlmodelc/"))
    }

    @Test("A symlink fails, even to an identical file")
    func symlink() throws {
        let f = try Fixture(files)
        defer { f.cleanup() }
        let real = f.root.appendingPathComponent("outside.json")
        try Fixture.write(#"{"a":1}"#, to: real)
        try FileManager.default.removeItem(at: f.url("config.json"))
        try FileManager.default.createSymbolicLink(at: f.url("config.json"), withDestinationURL: real)
        #expect(failure(f) == .notRegularFile(model: "test", file: "config.json"))
    }

    @Test("coremldata.bin: contents not compared, but size is capped")
    func compileStamp() throws {
        let f = try Fixture(files, stamps: ["enc.mlmodelc/coremldata.bin"])
        defer { f.cleanup() }
        try Fixture.write("another compile", to: f.url("enc.mlmodelc/coremldata.bin"))
        try f.verify()
        try Fixture.write(String(repeating: "x", count: 70_000), to: f.url("enc.mlmodelc/coremldata.bin"))
        #expect(failure(f) == .changed(model: "test", file: "enc.mlmodelc/coremldata.bin"))
    }

    @Test("A stamped coremldata.bin outside the catalog's stamp list is hashed")
    func stampOnlyWhenMarked() throws {
        let f = try Fixture(files)
        defer { f.cleanup() }
        try Fixture.write("another compile", to: f.url("enc.mlmodelc/coremldata.bin"))
        #expect(failure(f) == .changed(model: "test", file: "enc.mlmodelc/coremldata.bin"))
    }

    @Test("D-50: an unlisted whisper.cpp encoder next to the GGML is rejected (whisper.cpp would load it)")
    func unlistedWhisperEncoder() throws {
        let f = try Fixture(["ggml-model-q5_0.bin": "ggml"])
        defer { f.cleanup() }
        try f.verify()
        try Fixture.write("mil", to: f.url("ggml-model-encoder.mlmodelc/model.mil"))
        #expect(failure(f) == .unexpectedFile(model: "test", file: "ggml-model-encoder.mlmodelc/model.mil"))
    }

    @Test("An optional folder may be absent, but is fully checked when present")
    func optionalFolder() throws {
        let f = try Fixture(files, optionalDirs: ["enc.mlmodelc"])
        defer { f.cleanup() }
        try f.verify()
        try FileManager.default.removeItem(at: f.url("enc.mlmodelc/model.mil"))
        #expect(failure(f) == .missing(model: "test", file: "enc.mlmodelc/model.mil"))
        try FileManager.default.removeItem(at: f.url("enc.mlmodelc"))
        try f.verify()
    }
}

@Suite("SEC-02 / MODEL-02: format allowlist")
struct FormatTests {
    @Test(
        "Pickle, Python, GGUF and native code are refused",
        arguments: [
            "model.pt", "model.pth", "data.pkl", "model.nemo", "modeling.py", "model.gguf", "lib.dylib", "x.so",
            "pytorch_model.bin", "notes.txt",
        ])
    func denied(_ name: String) throws {
        let f = try Fixture([name: "x"])
        defer { f.cleanup() }
        #expect(failure(f) == .formatNotAllowed(model: "test", file: name))
    }

    @Test(
        "Configs that ask for remote code are refused",
        arguments: [
            #"{"auto_map": {"AutoModel": "x.Model"}}"#, #"{"trust_remote_code": true}"#,
        ])
    func remoteCode(_ config: String) throws {
        let f = try Fixture(["config.json": config])
        defer { f.cleanup() }
        #expect(failure(f) == .remoteCode(model: "test", file: "config.json"))
    }
}

@Suite("SEC-01 / SEC-03: registry")
struct RegistryTests {
    @Test("Paths are handed out only after verification")
    func verifiedOnly() throws {
        let f = try Fixture(["config.json": "{}"])
        defer { f.cleanup() }
        var entry = f.entry
        entry.id = ModelRegistry.ModelID.miLMMT.rawValue
        let registry = ModelRegistry(root: f.root, catalog: .init(models: [entry]))
        #expect(throws: ModelRegistry.RegistryError.self) { try registry.miLMMT() }
        try registry.verify([.miLMMT])
        #expect(try registry.miLMMT() == f.root.appendingPathComponent("m", isDirectory: true))
    }

    @Test("The bundled models.json covers every app model and no dev-only upload")
    func bundledCatalog() throws {
        let url = ModelRegistry.projectRoot.appendingPathComponent("App/LocalSoundSubtitles/models.json")
        let catalog = try ModelCatalog.load(from: url)
        for id in ModelRegistry.ModelID.allCases { #expect(catalog.entry(id.rawValue) != nil) }
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("dev-only"))
        #expect(!text.contains("aufklarer"))
        for entry in catalog.models {
            for rel in entry.files.keys { try ModelIntegrity.checkFormat(rel, model: entry.id) }
        }
    }
}
