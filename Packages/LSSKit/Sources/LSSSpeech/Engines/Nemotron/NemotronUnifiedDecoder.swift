import CoreML
import Foundation
import LSSCore
import os

/// Nemotron Unified 0.6B (English, Portuguese): decodes one ≤ 15 s window with the full-context
/// offline encoder, greedy RNN-T and a language prompt (research/20 WP3; our Core ML conversion,
/// `scripts/convert-nemotron-unified.sh`). Only the model: the window loop, clock and commit are the
/// shared `WindowedSpeechEngine`. Word times come from 80 ms encoder frames.
public final class NemotronUnifiedDecoder: WindowDecoder, @unchecked Sendable {
    // @unchecked: used only from its WindowedSpeechEngine actor (one decode at a time).
    public let id = "nemotron-unified"
    private let modelDir: URL
    private let language: Language
    private let computeUnits: MLComputeUnits
    private let windowSeconds: Double
    private let log = Logger(subsystem: "lss", category: "nemotron-unified")
    private let mel = AudioMelSpectrogram(
        sampleRate: 16000, nMels: 128, nFFT: 512, hopLength: 160, winLength: 400, preemph: 0.97, padTo: 0,
        windowPeriodic: false)

    private var models: Models?
    private var langMask: MLMultiArray?
    // Per-decoder input buffers (the models are shared between languages, these are not).
    private var melInput: MLMultiArray?
    private var melLength: MLMultiArray?
    private var frame: MLMultiArray?
    private var tokenInput: MLMultiArray?

    public init(
        modelDir: URL, language: Language, windowSeconds: Double, computeUnits: MLComputeUnits = .cpuAndNeuralEngine
    ) {
        self.modelDir = modelDir
        self.language = language
        self.windowSeconds = windowSeconds
        self.computeUnits = computeUnits
    }

    public func load() async throws {
        let m = try Models.shared(modelDir, computeUnits: computeUnits, id: id)
        guard abs(m.windowSeconds - windowSeconds) < 1e-6 else {
            throw EngineError.badConfig(
                engine: id, detail: "converted for \(m.windowSeconds) s windows, not \(windowSeconds) s")
        }
        guard let slot = m.slots[language.localeCode] ?? m.slots[language.baseCode], (0..<128).contains(slot) else {
            throw EngineError.unsupportedLanguage(engine: id, language)
        }
        let mask = try MLArrays.zeros([1, 128], .float32)
        mask[slot] = 1
        langMask = mask
        melInput = try MLArrays.zeros([1, 128, m.melFrames], .float32)
        melLength = try MLArrays.zeros([1], .int32)
        frame = try MLArrays.zeros([1, 1, 1024], .float16)
        tokenInput = try MLArrays.zeros([1, 1], .int32)
        models = m
        log.info(
            "loaded \(self.modelDir.lastPathComponent, privacy: .public) for \(self.language.localeCode, privacy: .public), slot \(slot, privacy: .public)"
        )
    }

    public func decode(_ samples: [Float], start: Double) throws -> [TimedWord] {
        // Core ML outputs are autoreleased, IOSurface-backed buffers: without a pool per window they
        // pile up in the async loop until allocation fails (seen at ~30 s of audio).
        try autoreleasepool { try decodeInPool(samples, start: start) }
    }

    private func decodeInPool(_ samples: [Float], start: Double) throws -> [TimedWord] {
        guard let m = models, let langMask, let melInput, let melLength, let frame, let tokenInput else {
            throw EngineError.notLoaded(engine: id)
        }
        // Raw log-mel (NeMo featurizer, center padding); per-feature normalization is in the encoder graph.
        let r = mel.computeFlatTransposed(audio: samples, lastAudioSample: 0)
        let n = min(r.numFrames, m.melFrames)
        let p = melInput.dataPointer.assumingMemoryBound(to: Float.self)
        memset(p, 0, melInput.count * 4)
        for t in 0..<n {
            for k in 0..<128 { p[k * m.melFrames + t] = r.mel[t * 128 + k] }
        }
        melLength[0] = NSNumber(value: n)
        let out = try m.encoder.prediction(
            from: MLDictionaryFeatureProvider(dictionary: [
                "mel": melInput, "mel_length": melLength, "language_mask": langMask,
            ]))
        let enc = try MLArrays.output(out, "encoded_output", engine: id)  // [1, T, 1024]
        let encLen = try MLArrays.output(out, "encoded_length", engine: id)[0].intValue

        // Greedy RNN-T; each piece keeps the encoder frame it was emitted at.
        var pieces: [(String, Int)] = []
        var (g, h, c) = m.sos
        let frames = min(encLen, enc.shape[1].intValue)
        let s1 = enc.strides[1].intValue
        let s2 = enc.strides[2].intValue
        let fp = frame.dataPointer.assumingMemoryBound(to: Float16.self)
        for t in 0..<frames {
            for d in 0..<1024 { fp[d] = Float16(MLArrays.value(enc, t * s1 + d * s2)) }
            var symbols = 0
            while symbols < 10 {
                let j = try m.joint.prediction(
                    from: MLDictionaryFeatureProvider(dictionary: ["decoder_output": g, "encoder_output": frame]))
                let logits = try MLArrays.output(j, "logits", engine: id)
                let tok = MLArrays.argmax(logits)
                if tok == m.blank || tok >= logits.count { break }
                symbols += 1
                if let piece = m.vocab[tok], !(piece.hasPrefix("<") && piece.hasSuffix(">")) {
                    pieces.append((piece, t))
                }
                (g, h, c) = try m.step(token: tok, h: h, c: c, input: tokenInput, engine: id)
            }
        }
        return Self.words(pieces, start: start, frameSeconds: m.frameSeconds)
    }

    /// SentencePiece pieces with frames → words. "▁," style punctuation attaches to the word before it.
    static func words(_ pieces: [(String, Int)], start: Double, frameSeconds: Double) -> [TimedWord] {
        var out: [TimedWord] = []
        var current = ""
        var first = 0
        var last = 0
        func close() {
            guard !current.isEmpty else { return }
            out.append(
                TimedWord(
                    current, start: start + Double(first) * frameSeconds, end: start + Double(last + 1) * frameSeconds))
            current = ""
        }
        for (piece, t) in pieces {
            let body = piece.drop { $0 == "▁" }
            if !body.isEmpty, body.allSatisfy({ $0.isPunctuation }), !current.isEmpty {
                // Punctuation is often emitted late (a full stop at the end of the following pause):
                // it joins the word but does not move its end time.
                current += body
            } else if piece.hasPrefix("▁") {
                close()
                current = String(body)
                first = t
                last = t
            } else {
                if current.isEmpty { first = t }
                current += piece
                last = t
            }
        }
        close()
        return out
    }

    /// The Core ML models and sidecars, loaded once per folder and shared by every language
    /// (English, pt-PT and pt-BR differ only in the prompt): one 1.1 GB copy in memory, not three.
    final class Models: @unchecked Sendable {
        let encoder: MLModel
        let decoder: MLModel
        let joint: MLModel
        let vocab: [Int: String]
        let slots: [String: Int]
        let blank: Int
        let melFrames: Int
        let frameSeconds: Double
        let windowSeconds: Double
        /// Decoder output, h and c after the start-of-sequence (blank) step: each window starts from it.
        private(set) var sos: (MLMultiArray, MLMultiArray, MLMultiArray)

        private static let cache = OSAllocatedUnfairLock<[URL: Models]>(initialState: [:])

        static func shared(_ dir: URL, computeUnits: MLComputeUnits, id: String) throws -> Models {
            if let m = cache.withLock({ $0[dir] }) { return m }
            let m = try Models(dir, computeUnits: computeUnits, id: id)
            cache.withLock { $0[dir] = m }
            return m
        }

        private init(_ dir: URL, computeUnits: MLComputeUnits, id: String) throws {
            let config = try readJSON(dir, "config.json", as: [String: Any].self, engine: id)
            guard config["mode"] as? String == "offline-window" else {
                throw EngineError.badConfig(engine: id, detail: "config.json: not an offline-window conversion")
            }
            func number<T>(_ key: String, _ range: ClosedRange<T>) throws -> T where T: Comparable {
                guard let v = config[key] as? T, range.contains(v) else {
                    throw EngineError.badConfig(engine: id, detail: "config.json: \(key) missing or out of range")
                }
                return v
            }
            // Never trap on config values (they are hash-verified, but stay defensive).
            blank = try number("blankTokenId", 0...100_000)
            melFrames = try number("melFrames", 100...3001)
            frameSeconds = try number("frameSeconds", 0.01...0.2)
            windowSeconds = try number("windowSeconds", 1.0...30.0)
            let hidden: Int = try number("decoderHidden", 1...4096)
            let layers: Int = try number("decoderLayers", 1...8)
            // vocab.json only, never tokenizer.model (D-23).
            let raw = try readJSON(dir, "vocab.json", as: [String: String].self, engine: id)
            vocab = Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in Int(k).map { ($0, v) } })
            guard !vocab.isEmpty else { throw EngineError.badConfig(engine: id, detail: "vocab.json is empty") }
            let langs = try readJSON(dir, "languages.json", as: [String: Any].self, engine: id)
            guard let slots = langs["promptDictionary"] as? [String: Int], !slots.isEmpty else {
                throw EngineError.badConfig(engine: id, detail: "languages.json: no promptDictionary")
            }
            self.slots = slots
            do {
                let cfg = MLModelConfiguration()
                cfg.computeUnits = computeUnits
                encoder = try MLModel(contentsOf: dir.appendingPathComponent("encoder.mlmodelc"), configuration: cfg)
                // The decoder and joint run ~200 tiny steps per window: the CPU avoids ANE dispatch overhead.
                let small = MLModelConfiguration()
                small.computeUnits = .cpuOnly
                decoder = try MLModel(contentsOf: dir.appendingPathComponent("decoder.mlmodelc"), configuration: small)
                joint = try MLModel(contentsOf: dir.appendingPathComponent("joint.mlmodelc"), configuration: small)
            } catch {
                throw EngineError.modelLoad(engine: id, detail: error.localizedDescription)
            }
            let zero = try MLArrays.zeros([layers, 1, hidden], .float16)
            sos = (zero, zero, zero)
            sos = try step(token: blank, h: zero, c: zero, input: MLArrays.zeros([1, 1], .int32), engine: id)
        }

        /// One prediction-network step.
        func step(token: Int, h: MLMultiArray, c: MLMultiArray, input: MLMultiArray, engine: String) throws -> (
            MLMultiArray, MLMultiArray, MLMultiArray
        ) {
            input[0] = NSNumber(value: token)
            let out = try decoder.prediction(
                from: MLDictionaryFeatureProvider(dictionary: ["token": input, "h": h, "c": c]))
            return (
                try MLArrays.output(out, "decoder_output", engine: engine),
                try MLArrays.output(out, "h_out", engine: engine),
                try MLArrays.output(out, "c_out", engine: engine)
            )
        }
    }
}
