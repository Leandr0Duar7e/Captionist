import Foundation
import LSSCore
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers
import os

/// LLM translators on the GPU through MLX Swift (D-18): MiLMMT-46-1B 8-bit and TranslateGemma-4B 4-bit.
/// Prompts and generation settings are ported from `bench/scripts/mt_mlx.py`.
public final class MLXTranslationEngine: TranslationEngine, @unchecked Sendable {
    public enum Kind: String, Sendable {
        case miLMMT = "milmmt-1b-8bit"
        case translateGemma = "translategemma-4b-4bit"
    }

    public let kind: Kind
    public var id: String { kind.rawValue }
    public let hardware = EngineHardware.mlxGPU
    private let directory: URL
    private let loader = ContainerLoader()
    private let log = Logger(subsystem: "lss", category: "mlx")

    public init(kind: Kind, directory: URL) {
        self.kind = kind
        self.directory = directory
    }

    public func prepare(from source: Language, to target: Language) async throws {
        _ = try await translate("Hello.", from: source, to: target)
    }

    public func translate(_ text: String, from source: Language, to target: Language) async throws -> String {
        let container = try await loader.container(directory)
        let words = text.split(separator: " ").count
        let maxTokens = min(400, 3 * words + 24)
        let kind = self.kind
        // One generation at a time on the GPU across all MLX engines (D-17).
        return try await MLXGate.shared.run {
            try await container.perform { context in
                let tokens: [Int]
                switch kind {
                case .miLMMT:
                    let s = source.englishName
                    let t = target.englishName
                    tokens = context.tokenizer.encode(
                        text: "Translate this from \(s) to \(t):\n\(s): \(text)\n\(t):", addSpecialTokens: true)
                case .translateGemma:
                    let content: [[String: any Sendable]] = [
                        [
                            "type": "text",
                            "source_lang_code": source == .english
                                ? "en" : (source.baseCode == "pt" ? "pt-BR" : source.baseCode),
                            "target_lang_code": target.rawValue,
                            "text": text,
                        ]
                    ]
                    tokens = try context.tokenizer.applyChatTemplate(messages: [["role": "user", "content": content]])
                }
                let input = LMInput(text: .init(tokens: MLXArray(tokens)))
                let params = GenerateParameters(maxTokens: maxTokens, temperature: 0)
                let (stream, task) = try generateTokensTask(input: input, parameters: params, context: context)
                var out: [Int] = []
                var stoppedEarly = false
                for await event in stream {
                    guard case .token(let id) = event else { continue }
                    out.append(id)
                    if kind == .miLMMT, context.tokenizer.decode(tokenIds: [id], skipSpecialTokens: true).contains("\n")
                    {
                        stoppedEarly = true
                        break
                    }
                }
                if stoppedEarly { task.cancel() }
                await task.value
                var result = context.tokenizer.decode(tokenIds: out, skipSpecialTokens: true)
                if let nl = result.firstIndex(of: "\n"), kind == .miLMMT { result = String(result[..<nl]) }
                return result.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    /// Frees the model (idle unload, D-19).
    public func unload() async {
        await loader.unload()
    }
}

private actor ContainerLoader {
    private var container: ModelContainer?
    private var loading: Task<ModelContainer, Error>?

    func container(_ dir: URL) async throws -> ModelContainer {
        if let container { return container }
        if let loading { return try await loading.value }
        let task = Task {
            try await LLMModelFactory.shared.loadContainer(from: dir, using: TransformersTokenizerLoader())
        }
        loading = task
        let c = try await task.value
        container = c
        loading = nil
        return c
    }

    func unload() {
        container = nil
    }
}

/// Serializes MLX generations (only one model generates at a time).
actor MLXGate {
    static let shared = MLXGate()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        }
        busy = true
        defer {
            if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
        }
        return try await work()
    }
}

/// Adapts swift-transformers' tokenizer to MLXLMCommon (same as the `#huggingFaceTokenizerLoader` macro).
struct TransformersTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        TokenizerBridge(try await AutoTokenizer.from(modelFolder: directory))
    }
}

struct TokenizerBridge: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer

    init(_ upstream: any Tokenizers.Tokenizer) { self.upstream = upstream }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(
                messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}
