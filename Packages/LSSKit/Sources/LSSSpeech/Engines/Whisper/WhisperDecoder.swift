import Foundation
import LSSCore
import os
import whisper

/// KB-Whisper (Swedish) through whisper.cpp in-process (Metal): decodes one ≤ 15 s window. Only the
/// model: the window loop, clock and commit are the shared `WindowedSpeechEngine`, exactly as for
/// English and Portuguese (D-47). Word times come from whisper.cpp DTW alignment (its default token
/// times are clamped or reversed). FLEURS sv: 7.7 % WER; SV→EN pipeline chrF++ 63.8.
public final class WhisperDecoder: WindowDecoder, @unchecked Sendable {
    // @unchecked: used only from its WindowedSpeechEngine actor; whisper.cpp contexts are not thread-safe.
    public var id: String { "whisper-\(modelPath.deletingLastPathComponent().lastPathComponent)" }
    private let modelPath: URL
    private let language: Language
    private let threads: Int32
    private let aheads: whisper_alignment_heads_preset
    private let log = Logger(subsystem: "lss", category: "whisper")
    private var ctx: OpaquePointer?

    public init(
        modelPath: URL, language: Language, aheads: whisper_alignment_heads_preset = WHISPER_AHEADS_MEDIUM,
        threads: Int32 = 6
    ) {
        self.modelPath = modelPath
        self.language = language
        self.threads = threads
        self.aheads = aheads
    }

    deinit { if let ctx { whisper_free(ctx) } }

    public func load() async throws {
        guard ctx == nil else { return }
        var cparams = whisper_context_default_params()
        cparams.use_gpu = true
        cparams.flash_attn = false  // DTW needs it off
        cparams.dtw_token_timestamps = true
        cparams.dtw_aheads_preset = aheads
        guard let c = whisper_init_from_file_with_params(modelPath.path, cparams) else {
            throw EngineError.modelLoad(engine: id, detail: modelPath.lastPathComponent)
        }
        ctx = c
        log.info("loaded \(self.modelPath.deletingLastPathComponent().lastPathComponent, privacy: .public)")
    }

    public func decode(_ samples: [Float], start: Double) throws -> [TimedWord] {
        guard let ctx else { throw EngineError.notLoaded(engine: id) }
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = threads
        params.no_context = true
        params.no_timestamps = false
        params.print_special = false
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.temperature = 0
        params.temperature_inc = 0
        params.suppress_blank = true
        params.token_timestamps = true
        let status: Int32 = language.baseCode.withCString { lang in
            params.language = lang
            return samples.withUnsafeBufferPointer { whisper_full(ctx, params, $0.baseAddress, Int32($0.count)) }
        }
        guard status == 0 else { throw EngineError.inference(engine: id, detail: "whisper_full returned \(status)") }
        let eot = whisper_token_eot(ctx)
        var tokens: [(String, Double, Double)] = []
        for seg in 0..<whisper_full_n_segments(ctx) {
            for i in 0..<whisper_full_n_tokens(ctx, seg) {
                let d = whisper_full_get_token_data(ctx, seg, i)
                guard d.id < eot else { continue }  // special and timestamp tokens
                guard let cText = whisper_full_get_token_text(ctx, seg, i) else { continue }
                // DTW time (cs); -1 when DTW gave none: then the coarse t0.
                let t = d.t_dtw >= 0 ? Double(d.t_dtw) / 100 : Double(d.t0) / 100
                tokens.append((String(cString: cText), start + t, start + t + 0.02))
            }
        }
        return Self.words(tokens)
    }

    /// BPE tokens (" Hej", ",", " på") → words. Punctuation joins the word before it without moving its
    /// end. whisper.cpp token times can be clamped or reversed; each word is kept monotonic.
    static func words(_ tokens: [(String, Double, Double)]) -> [TimedWord] {
        var out: [TimedWord] = []
        for (text, t0, t1) in tokens {
            let body = text.trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { continue }
            let punct = body.allSatisfy { $0.isPunctuation }
            if punct || !text.hasPrefix(" "), var last = out.popLast() {
                last.text += body
                if !punct { last.end = max(last.end, t1) }
                out.append(last)
            } else {
                let start = max(t0, out.last?.end ?? t0)
                out.append(TimedWord(body, start: start, end: max(start, t1)))
            }
        }
        return out
    }
}
