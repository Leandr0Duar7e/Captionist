import Foundation
import LSSCore
import os
import whisper

/// KB-Whisper-small through whisper.cpp in-process: Core ML encoder on the ANE, decoder on Metal (D-15).
/// Sliding window (4 s max, 0.2 s hop) with LocalAgreement-2 and the committed-text prompt
/// (port of `bench/scripts/whisper_stream.py`, final config).
public final class WhisperEngine: SpeechEngine, @unchecked Sendable {
    public let id = "whisper-kb-small"
    private let modelPath: URL
    private let language: Language
    private let hop: Double
    private let threads: Int32
    private let log = Logger(subsystem: "lss", category: "whisper")

    private var ctx: OpaquePointer?
    private var agreement: LocalAgreement
    private var audio: [Float] = []
    private var audioOffset = 0  // absolute sample index of audio[0]
    private var totalSamples = 0
    private var nextDecodeAt: Double
    public private(set) var decodeMs: [Double] = []

    public init(modelPath: URL, language: Language, maxWindow: Double = 4.0, hop: Double = 0.2, threads: Int32 = 6) {
        self.modelPath = modelPath
        self.language = language
        self.hop = hop
        self.threads = threads
        agreement = LocalAgreement(maxWindow: maxWindow)
        nextDecodeAt = hop
    }

    deinit {
        if let ctx { whisper_free(ctx) }
    }

    public func load() async throws {
        var cparams = whisper_context_default_params()
        cparams.use_gpu = true
        cparams.flash_attn = true
        guard let c = whisper_init_from_file_with_params(modelPath.path, cparams) else {
            throw NSError(
                domain: "Whisper", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot load \(modelPath.path)"])
        }
        ctx = c
        log.info("loaded \(self.modelPath.lastPathComponent, privacy: .public)")
    }

    public func warmUp() async throws {
        // Two decodes of 2 s of silence, as the bench did (first Core ML run compiles for the ANE).
        for _ in 0..<2 { _ = try decode([Float](repeating: 0, count: 32_000), offset: 0, prompt: "") }
    }

    public func feed(_ samples: [Float]) async throws -> TranscriptUpdate {
        audio.append(contentsOf: samples)
        totalSamples += samples.count
        let now = Double(totalSamples) / 16_000
        guard now >= nextDecodeAt else { return TranscriptUpdate() }
        let update = try step(now: now, isLast: false)
        // A decode slower than the hop must not build a backlog: wait at least as long as it took.
        nextDecodeAt = now + max(hop, (decodeMs.last ?? 0) / 1000 * 1.1)
        return update
    }

    public func flush() async throws -> TranscriptUpdate {
        try step(now: Double(totalSamples) / 16_000, isLast: true)
    }

    public func finalizePending() async -> TranscriptUpdate {
        let words = agreement.commitPending()
        return words.isEmpty ? TranscriptUpdate() : TranscriptUpdate(newStable: words.map(\.text))
    }

    public func reset() async {
        let now = Double(totalSamples) / 16_000
        agreement.reset(at: now)
        trimAudio()
    }

    private func step(now: Double, isLast: Bool) throws -> TranscriptUpdate {
        let start = agreement.bufferStart
        guard now - start >= 0.3 || isLast else { return TranscriptUpdate() }
        let from = max(Int(start * 16_000) - audioOffset, 0)
        let to = min(Int(now * 16_000) - audioOffset, audio.count)
        guard to > from else { return TranscriptUpdate() }
        let hyp = try decode(Array(audio[from..<to]), offset: start, prompt: agreement.prompt)
        let pendingBefore = agreement.pending.map(\.text)
        let newly = agreement.process(hypothesis: hyp, audioNow: now, isLast: isLast)
        trimAudio()
        let tentative = agreement.pending.map(\.text)
        if newly.isEmpty && tentative == pendingBefore { return TranscriptUpdate() }
        return TranscriptUpdate(newStable: newly.map(\.text), tentative: tentative)
    }

    private func trimAudio() {
        let keepFrom = Int(agreement.bufferStart * 16_000)
        let drop = keepFrom - audioOffset
        if drop > 16_000 {
            let d = min(drop, audio.count)
            audio.removeFirst(d)
            audioOffset += d
        }
    }

    /// One greedy decode of `samples`; words get absolute times spread over their segment.
    private func decode(_ samples: [Float], offset: Double, prompt: String) throws -> [TimedWord] {
        guard let ctx else { return [] }
        let t0 = DispatchTime.now().uptimeNanoseconds
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = threads
        params.no_context = true
        params.no_timestamps = false
        params.single_segment = false
        params.print_special = false
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.temperature = 0
        params.temperature_inc = 0
        params.greedy.best_of = 1
        params.suppress_blank = true
        let lang = language.baseCode
        let status: Int32 = lang.withCString { langPtr in
            prompt.withCString { promptPtr in
                params.language = langPtr
                params.initial_prompt = prompt.isEmpty ? nil : promptPtr
                return samples.withUnsafeBufferPointer { buf in
                    whisper_full(ctx, params, buf.baseAddress, Int32(buf.count))
                }
            }
        }
        guard status == 0 else {
            throw NSError(
                domain: "Whisper", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "whisper_full failed"])
        }
        var words: [TimedWord] = []
        for s in 0..<whisper_full_n_segments(ctx) {
            let text = String(cString: whisper_full_get_segment_text(ctx, s))
            let t0s = offset + Double(whisper_full_get_segment_t0(ctx, s)) / 100
            let t1s = offset + Double(whisper_full_get_segment_t1(ctx, s)) / 100
            let parts = text.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !parts.isEmpty else { continue }
            let step = (t1s - t0s) / Double(parts.count)
            for (i, w) in parts.enumerated() {
                words.append(TimedWord(w, start: t0s + Double(i) * step, end: t0s + Double(i + 1) * step))
            }
        }
        decodeMs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        if decodeMs.count > 2000 { decodeMs.removeFirst(1000) }
        return words
    }
}
