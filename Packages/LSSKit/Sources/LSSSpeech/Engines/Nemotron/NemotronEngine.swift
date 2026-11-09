import CoreML
import Foundation
import LSSCore
import os

/// Nemotron 3.5 streaming at its trained 320 ms chunk (att_context_size [56, 3]) on the ANE (D-14).
/// Port of `bench/swift/AsrBench/Sources/asrbench/Nemo320.swift` ("stream" mel, greedy RNN-T).
///
/// Tokens never revise, but the last word can still grow ("the" → "themes"), so it stays
/// tentative until the next word starts, a chunk passes without new tokens, or `flush()`.
public final class NemotronEngine: SpeechEngine, @unchecked Sendable {
    public var id: String { "nemotron-\(chunkSamples / 16)" }
    private let modelDir: URL
    private let language: Language
    private let computeUnits: MLComputeUnits
    private let log = Logger(subsystem: "lss", category: "nemotron")

    /// From config.json "streaming" (320 ms: 5120 samples / 32 mel frames; 160 ms: 2560 / 16).
    private var chunkSamples = 5120
    private var melFrames = 32
    private let lookahead = 96
    private let mel = AudioMelSpectrogram(
        sampleRate: 16000, nMels: 128, nFFT: 512, hopLength: 160, winLength: 400, preemph: 0.97, padTo: 0,
        windowPeriodic: false)

    private var encoder: MLModel!
    private var decoder: MLModel!
    private var joint: MLModel!
    private var vocab: [Int: String] = [:]
    /// Token ids of sentence-ending and comma pieces (".", "▁.", "?", "!" / ",", "▁,").
    private var endIds: [Int] = []
    private var commaIds: [Int] = []
    /// Diagnostics: per decoder frame where the joint chose blank, (audio s, P(sentence end), P(comma)).
    public private(set) var punctTrace: [(Double, Float, Float)] = []
    public var tracePunctuation = false
    private var blank = 0
    private var langMask: MLMultiArray!

    private var preCache: MLMultiArray!
    private var cacheChannel: MLMultiArray!
    private var cacheTime: MLMultiArray!
    private var cacheLen: MLMultiArray!
    private var h: MLMultiArray!
    private var c: MLMultiArray!
    private var decOut: MLMultiArray!
    private var frame: MLMultiArray!
    private var tokenInput: MLMultiArray!
    private var lengthInput: MLMultiArray!

    // Audio kept for mel context; trimmed as chunks are consumed.
    private var audio: [Float] = []
    private var audioOffset = 0  // absolute sample index of audio[0]
    private var nextChunk = 0
    private var currentWord = ""  // pieces of the word still growing
    /// Decoder frames since the last emitted token.
    private var blankFrames = 0
    static let wordEndFrames = 4
    public private(set) var encoderMs: [Double] = []

    public init(modelDir: URL, language: Language, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) {
        self.modelDir = modelDir
        self.language = language
        self.computeUnits = computeUnits
    }

    public func load() async throws {
        let cfg = MLModelConfiguration()
        cfg.computeUnits = computeUnits
        encoder = try MLModel(contentsOf: modelDir.appendingPathComponent("encoder.mlmodelc"), configuration: cfg)
        decoder = try MLModel(contentsOf: modelDir.appendingPathComponent("decoder.mlmodelc"), configuration: cfg)
        joint = try MLModel(contentsOf: modelDir.appendingPathComponent("joint.mlmodelc"), configuration: cfg)
        let config =
            try JSONSerialization.jsonObject(with: Data(contentsOf: modelDir.appendingPathComponent("config.json")))
            as? [String: Any]
        blank = config?["blankTokenId"] as? Int ?? 13087
        if let streaming = config?["streaming"] as? [String: Any], let mf = streaming["melFrames"] as? Int,
            mf == 16 || mf == 32
        {
            melFrames = mf
            chunkSamples = mf * 160
        }
        // vocab.json only, never tokenizer.model (D-23).
        let rawVocab =
            try JSONSerialization.jsonObject(with: Data(contentsOf: modelDir.appendingPathComponent("vocab.json")))
            as? [String: String] ?? [:]
        vocab = Dictionary(uniqueKeysWithValues: rawVocab.compactMap { k, v in Int(k).map { ($0, v) } })
        endIds = vocab.filter { [".", "?", "!"].contains($0.value.replacingOccurrences(of: "▁", with: "")) }.map(\.key)
        commaIds = vocab.filter { $0.value.replacingOccurrences(of: "▁", with: "") == "," }.map(\.key)
        let langs =
            try JSONSerialization.jsonObject(with: Data(contentsOf: modelDir.appendingPathComponent("languages.json")))
            as? [String: Any]
        let slots = langs?["promptDictionary"] as? [String: Int] ?? [:]
        let code = language == .english ? "en-US" : language.rawValue
        guard let slot = slots[code] ?? slots[language.baseCode] else {
            throw NSError(
                domain: "Nemotron", code: 1, userInfo: [NSLocalizedDescriptionKey: "no prompt slot for \(code)"])
        }
        langMask = try Self.zeros([1, 128], .float32)
        langMask[slot] = 1
        frame = try Self.zeros([1, 1, 1024], .float16)
        tokenInput = try Self.zeros([1, 1], .int32)
        lengthInput = try Self.zeros([1], .int32)
        lengthInput[0] = NSNumber(value: melFrames)
        try resetState()
        log.info(
            "loaded \(self.modelDir.lastPathComponent, privacy: .public) for \(code, privacy: .public), slot \(slot)")
    }

    public func warmUp() async throws {
        _ = try feedSync([Float](repeating: 0, count: 16_000))
        try resetState()
        encoderMs = []
    }

    public func feed(_ samples: [Float]) async throws -> TranscriptUpdate {
        try feedSync(samples)
    }

    public func flush() async throws -> TranscriptUpdate {
        let needed = (nextChunk + 1) * chunkSamples + lookahead - (audioOffset + audio.count)
        var update = needed > 0 ? try feedSync([Float](repeating: 0, count: needed)) : TranscriptUpdate()
        if !currentWord.isEmpty {
            update.newStable.append(currentWord)
            currentWord = ""
        }
        update.tentative = []
        return update
    }

    public func finalizePending() async -> TranscriptUpdate {
        // Only once the model itself has seen the word end (no token for 2 frames); otherwise a pause
        // inside a word ("veícul|o") would split it. The coordinator asks again on the next block.
        guard !currentWord.isEmpty, blankFrames >= 2 else { return TranscriptUpdate() }
        defer { currentWord = "" }
        return TranscriptUpdate(newStable: [currentWord])
    }

    public func reset() async {
        try? resetState()
    }

    // MARK: - Streaming loop

    private func feedSync(_ samples: [Float]) throws -> TranscriptUpdate {
        audio.append(contentsOf: samples)
        var stable: [String] = []
        var changed = false
        while audioOffset + audio.count >= (nextChunk + 1) * chunkSamples + lookahead {
            let pieces = try processChunk(nextChunk)
            nextChunk += 1
            if pieces.isEmpty {
                // No token for `wordEndFrames` decoder frames (80 ms each): the word is finished.
                if blankFrames >= Self.wordEndFrames, !currentWord.isEmpty {
                    stable.append(currentWord)
                    currentWord = ""
                    changed = true
                }
                continue
            }
            changed = true
            for piece in pieces {
                let body = piece.drop { $0 == "▁" }
                if piece.hasPrefix("▁"), !body.isEmpty, body.allSatisfy({ $0.isPunctuation }) {
                    // "▁," and "▁." attach to the word before them.
                    currentWord += body
                } else if piece.hasPrefix("▁") {
                    if !currentWord.isEmpty { stable.append(currentWord) }
                    currentWord = String(piece.dropFirst())
                } else {
                    currentWord += piece
                }
            }
        }
        // A word that just got its punctuation is finished (unless more pieces follow, e.g. "U.S.").
        if let last = currentWord.last, ",.?!;:".contains(last) {
            stable.append(currentWord)
            currentWord = ""
            changed = true
        }
        trimAudio()
        guard changed else { return TranscriptUpdate() }
        return TranscriptUpdate(
            newStable: stable.filter { !$0.isEmpty }, tentative: currentWord.isEmpty ? [] : [currentWord])
    }

    private func resetState() throws {
        preCache = try Self.zeros([1, 128, 9], .float32)
        cacheChannel = try Self.zeros([24, 1, 56, 1024], .float32)
        cacheTime = try Self.zeros([24, 1, 1024, 8], .float32)
        cacheLen = try Self.zeros([1], .int32)
        h = try Self.zeros([2, 1, 640], .float16)
        c = try Self.zeros([2, 1, 640], .float16)
        try runDecoder(token: blank)
        audio = []
        audioOffset = 0
        nextChunk = 0
        blankFrames = 0
        currentWord = ""
    }

    private func trimAudio() {
        // Keep 256 samples of left context before the next chunk.
        let keepFrom = nextChunk * chunkSamples - 256
        let drop = keepFrom - audioOffset
        if drop > 16_000 {
            audio.removeFirst(drop)
            audioOffset += drop
        }
    }

    private func sample(_ absolute: Int) -> Float {
        let i = absolute - audioOffset
        return i >= 0 && i < audio.count ? audio[i] : 0
    }

    private func melChunk(_ k: Int) throws -> MLMultiArray {
        let out = try MLMultiArray(shape: [1, 128, NSNumber(value: melFrames)], dataType: .float32)
        let p = out.dataPointer.assumingMemoryBound(to: Float.self)
        // Frames are centred at t*160 and need samples [k*chunk-256, (k+1)*chunk+96).
        let start = k * chunkSamples - 256
        var seg = [Float](repeating: 0, count: chunkSamples + 352)
        for i in 0..<seg.count where start + i >= 0 { seg[i] = sample(start + i) }
        let last: Float = start - 1 >= 0 ? sample(start - 1) : 0
        let r = mel.computeFlatTransposed(
            audio: seg, lastAudioSample: last, paddingMode: .prePadded, expectedFrameCount: melFrames)
        let floor = Foundation.log(powf(2, -24))
        for t in 0..<melFrames {
            for m in 0..<128 {
                p[m * melFrames + t] = t < r.numFrames ? r.mel[t * 128 + m] : floor
            }
        }
        return out
    }

    /// Runs one 320 ms chunk; returns the vocab pieces decoded.
    private func processChunk(_ k: Int) throws -> [String] {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "audio_signal": melChunk(k), "audio_length": lengthInput!, "cache_last_channel": cacheChannel!,
            "cache_last_channel_len": cacheLen!, "cache_last_time": cacheTime!, "language_mask": langMask!,
            "pre_cache": preCache!,
        ])
        let out = try encoder.prediction(from: input)
        preCache = out.featureValue(for: "new_pre_cache")!.multiArrayValue!
        cacheChannel = out.featureValue(for: "new_cache_last_channel")!.multiArrayValue!
        cacheTime = out.featureValue(for: "new_cache_last_time")!.multiArrayValue!
        cacheLen = out.featureValue(for: "new_cache_last_channel_len")!.multiArrayValue!
        let enc = out.featureValue(for: "encoded_output")!.multiArrayValue!  // [1, frames, 1024]
        encoderMs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        if encoderMs.count > 2000 { encoderMs.removeFirst(1000) }

        var pieces: [String] = []
        let frames = enc.shape[1].intValue
        let s1 = enc.strides[1].intValue
        let s2 = enc.strides[2].intValue
        let fp = frame.dataPointer.assumingMemoryBound(to: Float16.self)
        for t in 0..<frames {
            for d in 0..<1024 { fp[d] = Float16(Self.value(enc, t * s1 + d * s2)) }
            var symbols = 0
            while symbols < 10 {
                let j = try joint.prediction(
                    from: MLDictionaryFeatureProvider(dictionary: [
                        "decoder_output": decOut!, "encoder_output": frame!,
                    ]))
                let logits = j.featureValue(for: "logits")!.multiArrayValue!
                let tok = Self.argmax(logits)
                if tok == blank {
                    if symbols == 0 { blankFrames += 1 }
                    if tracePunctuation {
                        let (pe, pc) = Self.probabilities(logits, endIds, commaIds)
                        let sec = Double(chunkSamples) / 16_000
                        punctTrace.append((Double(k) * sec + Double(t + 1) * sec / Double(frames), pe, pc))
                    }
                    break
                }
                symbols += 1
                blankFrames = 0
                if let piece = vocab[tok], !(piece.hasPrefix("<") && piece.hasSuffix(">")) {
                    pieces.append(piece)
                }
                try runDecoder(token: tok)
            }
        }
        return pieces
    }

    private func runDecoder(token: Int) throws {
        tokenInput[0] = NSNumber(value: token)
        let out = try decoder.prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["token": tokenInput!, "h": h!, "c": c!]))
        decOut = out.featureValue(for: "decoder_output")!.multiArrayValue!
        h = out.featureValue(for: "h_out")!.multiArrayValue!
        c = out.featureValue(for: "c_out")!.multiArrayValue!
    }

    // MARK: - Helpers

    static func zeros(_ shape: [Int], _ type: MLMultiArrayDataType) throws -> MLMultiArray {
        let a = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: type)
        let bytes = type == .float16 ? 2 : 4
        memset(a.dataPointer, 0, a.count * bytes)
        return a
    }

    @inline(__always) static func value(_ a: MLMultiArray, _ i: Int) -> Float {
        switch a.dataType {
        case .float16: Float(a.dataPointer.assumingMemoryBound(to: Float16.self)[i])
        case .float32: a.dataPointer.assumingMemoryBound(to: Float.self)[i]
        default: a[i].floatValue
        }
    }

    /// Softmax mass of two token sets.
    static func probabilities(_ a: MLMultiArray, _ x: [Int], _ y: [Int]) -> (Float, Float) {
        let n = a.count
        var m = -Float.infinity
        for i in 0..<n { m = max(m, value(a, i)) }
        var z: Float = 0
        for i in 0..<n { z += expf(value(a, i) - m) }
        let px = x.reduce(Float(0)) { $0 + expf(value(a, $1) - m) } / z
        let py = y.reduce(Float(0)) { $0 + expf(value(a, $1) - m) } / z
        return (px, py)
    }

    static func argmax(_ a: MLMultiArray) -> Int {
        let n = a.count
        var best = 0
        var bestV = -Float.infinity
        if a.dataType == .float16 {
            let p = a.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<n {
                let v = Float(p[i])
                if v > bestV {
                    bestV = v
                    best = i
                }
            }
        } else {
            for i in 0..<n {
                let v = value(a, i)
                if v > bestV {
                    bestV = v
                    best = i
                }
            }
        }
        return best
    }
}
