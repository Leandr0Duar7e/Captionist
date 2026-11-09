// lss-diagnose: runs engines and the full pipeline on recorded files (TEST-PLAN L2/L3).
//
//   lss-diagnose asr --lang en|pt-BR|pt-PT|sv --file X.wav [--realtime] [--out report.json]
//   lss-diagnose mt --src en --tgt pt-PT --engine appleLowLatency|appleHighFidelity|miLMMT|translateGemma
//                   (--text "..." | --tasks tasks.jsonl --out out.jsonl)
//   lss-diagnose pipeline --src en --tgt pt-PT|none --file X.wav [--out events.json]
//   lss-diagnose vad --file X.wav
//
// `asr` writes the bench report format, so bench/scripts/latency.py and wer.py score it unchanged.

import Foundation
import LSSAudio
import LSSCore
import LSSModels
import LSSRuntime
import LSSSpeech
import LSSTranslation

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: "--\(name)"), i + 1 < a.count else { return nil }
    return a[i + 1]
}

func flag(_ name: String) -> Bool { CommandLine.arguments.contains("--\(name)") }

func language(_ code: String?) -> Language? {
    guard let code else { return nil }
    switch code.lowercased() {
    case "en", "en-us": return .english
    case "pt", "pt-br", "ptbr": return .portugueseBR
    case "pt-pt", "ptpt": return .portuguesePT
    case "sv", "sv-se": return .swedish
    default: return nil
    }
}

func stderr(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

func percentile(_ xs: [Double], _ p: Double) -> Double {
    guard !xs.isEmpty else { return 0 }
    let s = xs.sorted()
    return s[min(s.count - 1, Int(Double(s.count) * p))]
}

struct Update: Codable {
    var wall: Double
    var words: Int
    var text: String
    var isFinal: Bool
    var committed: String
}
struct Report: Codable {
    var engine: String
    var language: String
    var file: String
    var audioSeconds: Double
    var realtime: Bool
    var loadSeconds: Double
    var processSeconds: Double
    var finalText: String
    var updates: [Update]
    var words: [String]
    /// Nemotron, --trace-punct: [audio s, P(sentence end), P(comma)] per blank frame.
    var punct: [[Double]]? = nil
}

func runASR() async throws {
    guard let lang = language(arg("lang")), let file = arg("file") else {
        stderr("usage: asr --lang en|pt-BR|pt-PT|sv --file X.wav [--realtime] [--out report.json]")
        exit(2)
    }
    let factory = try EngineFactory()
    try factory.registry.verify(EngineFactory.requiredModels(source: lang, target: nil))
    let t0 = ContinuousClock.now
    let engine = try factory.speechEngine(for: lang)
    try await engine.load()
    try await engine.warmUp()
    if flag("trace-punct"), let n = engine as? NemotronEngine { n.tracePunctuation = true }
    let loadSeconds = (ContinuousClock.now - t0).seconds
    let samples = try FileAudioSource.readMono16k(URL(fileURLWithPath: file))
    let realtime = flag("realtime")
    let block = 320  // 20 ms
    var stable: [String] = []
    var tentative: [String] = []
    var updates: [Update] = []
    var feedMs: [Double] = []
    let start = ContinuousClock.now
    var i = 0
    var k = 0
    while i < samples.count {
        let chunk = Array(samples[i..<min(i + block, samples.count)])
        let f0 = ContinuousClock.now
        let u = try await engine.feed(chunk)
        feedMs.append((ContinuousClock.now - f0).milliseconds)
        if !u.isEmpty {
            stable += u.newStable
            tentative = u.tentative
            let shown = (stable + tentative).joined(separator: " ")
            updates.append(
                Update(
                    wall: (ContinuousClock.now - start).seconds, words: stable.count + tentative.count,
                    text: shown, isFinal: false, committed: stable.joined(separator: " ")))
        }
        i += block
        k += 1
        if realtime { try await Task.sleep(until: start + .milliseconds(20 * k), clock: .continuous) }
    }
    let last = try await engine.flush()
    stable += last.newStable
    // Same sanitizer as the pipeline (VAD-02), so scores match what the viewer sees.
    let sanitizer = TextSanitizer()
    let finalText = sanitizer.removeBlockedPhrases(sanitizer.cleanWords(stable)).joined(separator: " ")
    updates.append(
        Update(
            wall: (ContinuousClock.now - start).seconds, words: stable.count, text: finalText, isFinal: true,
            committed: finalText))
    let processSeconds = (ContinuousClock.now - start).seconds
    let busy = feedMs.filter { $0 > 1 }
    stderr(
        "\(engine.id) \(lang.rawValue): load+warm \(String(format: "%.2f", loadSeconds)) s, process \(String(format: "%.2f", processSeconds)) s for \(String(format: "%.1f", Double(samples.count) / 16000)) s audio"
    )
    stderr(
        "busy feeds: n=\(busy.count) p50 \(String(format: "%.1f", percentile(busy, 0.5))) ms p90 \(String(format: "%.1f", percentile(busy, 0.9))) ms"
    )
    if let n = engine as? NemotronEngine {
        stderr(
            "nemotron encoder p50 \(String(format: "%.1f", percentile(n.encoderMs, 0.5))) ms p90 \(String(format: "%.1f", percentile(n.encoderMs, 0.9))) ms per 320 ms chunk"
        )
    }
    if let w = engine as? WhisperEngine {
        stderr(
            "whisper decode p50 \(String(format: "%.0f", percentile(w.decodeMs, 0.5))) ms p90 \(String(format: "%.0f", percentile(w.decodeMs, 0.9))) ms per window"
        )
    }
    print(finalText)
    if let out = arg("out") {
        let report = Report(
            engine: "lss-\(engine.id)", language: lang.rawValue, file: file,
            audioSeconds: Double(samples.count) / 16000,
            realtime: realtime, loadSeconds: loadSeconds, processSeconds: processSeconds, finalText: finalText,
            updates: updates, words: [],
            punct: (engine as? NemotronEngine)?.punctTrace.map { [$0.0, Double($0.1), Double($0.2)] })
        try JSONEncoder().encode(report).write(to: URL(fileURLWithPath: out))
    }
}

struct MTTask: Codable {
    var id: String
    var src: String?
    var tgt: String?
    var text: String
}
struct MTResult: Codable {
    var id: String
    var out: String
    var ms: Double
}

func runMT() async throws {
    guard let src = language(arg("src")), let tgt = language(arg("tgt")),
        let engineName = arg("engine"), let id = TranslationEngineID(rawValue: engineName)
    else {
        stderr(
            "usage: mt --src en --tgt pt-PT --engine appleLowLatency|appleHighFidelity|miLMMT|translateGemma (--text T | --tasks F --out O)"
        )
        exit(2)
    }
    let factory = try EngineFactory()
    switch id {
    case .miLMMT: try factory.registry.verify([.miLMMT])
    case .translateGemma: try factory.registry.verify([.translateGemma])
    case .appleLowLatency, .appleHighFidelity: break
    }
    let engine = try factory.translationEngine(id)
    let t0 = ContinuousClock.now
    try await engine.prepare(from: src, to: tgt)
    stderr("\(engine.id) prepare \(String(format: "%.2f", (ContinuousClock.now - t0).seconds)) s")
    if let text = arg("text") {
        let s = ContinuousClock.now
        let out = try await engine.translate(text, from: src, to: tgt)
        stderr("\(String(format: "%.0f", (ContinuousClock.now - s).milliseconds)) ms")
        print(out)
        return
    }
    guard let tasksPath = arg("tasks") else { exit(2) }
    let lines = try String(contentsOfFile: tasksPath, encoding: .utf8).split(separator: "\n")
    var results: [MTResult] = []
    var ms: [Double] = []
    let limit = Int(arg("limit") ?? "") ?? .max
    for line in lines.prefix(limit) {
        let task = try JSONDecoder().decode(MTTask.self, from: Data(line.utf8))
        let s = ContinuousClock.now
        let out = try await engine.translate(task.text, from: src, to: tgt)
        let dt = (ContinuousClock.now - s).milliseconds
        ms.append(dt)
        results.append(MTResult(id: task.id, out: out, ms: dt))
    }
    stderr(
        "\(engine.id) \(results.count) lines: p50 \(String(format: "%.0f", percentile(ms, 0.5))) ms p90 \(String(format: "%.0f", percentile(ms, 0.9))) ms"
    )
    if let out = arg("out") {
        let data = try results.map { String(data: try JSONEncoder().encode($0), encoding: .utf8)! }.joined(
            separator: "\n")
        try data.write(toFile: out, atomically: true, encoding: .utf8)
    }
}

func runVAD() async throws {
    guard let file = arg("file") else { exit(2) }
    let factory = try EngineFactory()
    try factory.registry.verify([.sileroVAD])
    let vad = try factory.vad()
    try await vad.load()
    let samples = try FileAudioSource.readMono16k(URL(fileURLWithPath: file))
    let probs = try await vad.process(samples)
    var gate = SpeechGate()
    var ends = 0
    for p in probs where gate.feed([p]) { ends += 1 }
    let speech = probs.filter { $0 >= 0.5 }.count
    print(
        "chunks \(probs.count), speech \(String(format: "%.0f", 100 * Double(speech) / Double(max(probs.count, 1))))%, utterance ends \(ends)"
    )
}

struct PipelineLog: Codable {
    var t: Double
    var kind: String
    var text: String
}

func runPipeline() async throws {
    guard let src = language(arg("src")), let file = arg("file") else {
        stderr("usage: pipeline --src en --tgt pt-PT|none --file X.wav [--out events.json] [--fast]")
        exit(2)
    }
    let tgt = language(arg("tgt"))
    let mode = CaptionMode.resolve(source: src, target: tgt)
    let factory = try EngineFactory()
    let tv = ContinuousClock.now
    try factory.registry.verify(EngineFactory.requiredModels(source: src, target: tgt))
    stderr("models verified in \(String(format: "%.2f", (ContinuousClock.now - tv).seconds)) s")
    let speech = try factory.speechEngine(for: src)
    let vad = try factory.vad()
    let t0 = ContinuousClock.now
    try await speech.load()
    try await speech.warmUp()
    try await vad.load()
    var plan: TranslationPlan?
    if case .translate(let target) = mode {
        plan = try factory.translationPlan(from: src, to: target)
        if let plan {
            try await plan.commit.prepare(from: src, to: target)
            try await plan.draft?.prepare(from: src, to: target)
            stderr("plan: \(plan.commit.id), fallback \(plan.draft?.id ?? "-")")
        }
    }
    stderr("ready in \(String(format: "%.2f", (ContinuousClock.now - t0).seconds)) s; mode \(mode)")

    let log = LogBox()
    let start = ContinuousClock.now
    let done = AsyncStream.makeStream(of: Void.self)
    let source = FileAudioSource(url: URL(fileURLWithPath: file), realTime: !flag("fast"))
    let pipeline = PipelineCoordinator(
        config: pipelineConfig(src, mode), audio: source, speech: speech, vad: vad, plan: plan,
        onCaption: { state in
            let t = (ContinuousClock.now - start).seconds
            print(String(format: "%7.2f  ", t) + state.lines.joined(separator: " | "))
            log.add(PipelineLog(t: t, kind: "caption", text: state.lines.joined(separator: " ")))
        },
        onEvent: { event in
            let t = (ContinuousClock.now - start).seconds
            switch event {
            case .words(let w): log.add(PipelineLog(t: t, kind: "asr", text: w.joined(separator: " ")))
            case .translation(.committed(let c, let text)): log.add(PipelineLog(t: t, kind: "commit#\(c)", text: text))
            case .block(let i, let text): log.add(PipelineLog(t: t, kind: "block#\(i)", text: text))
            case .error(let e): stderr("error: \(e)")
            case .audioEnded: done.continuation.yield()
            default: break
            }
        })
    try await pipeline.start()
    for await _ in done.stream { break }
    try await Task.sleep(for: .seconds(3))
    await pipeline.stop()
    if let out = arg("out") {
        try JSONEncoder().encode(log.items).write(to: URL(fileURLWithPath: out))
    }
}

/// Block rule overrides for experiments: --block-soft N --block-max N --block-secs S --block-min N.
func pipelineConfig(_ src: Language, _ mode: CaptionMode) -> PipelineCoordinator.Configuration {
    var c = PipelineCoordinator.Configuration(source: src, mode: mode)
    if let v = arg("block-soft").flatMap(Int.init) { c.blocks.softFrom = v }
    if let v = arg("block-max").flatMap(Int.init) { c.blocks.maxWords = v }
    if let v = arg("block-secs").flatMap(Double.init) { c.blocks.maxSeconds = v }
    if let v = arg("block-min").flatMap(Int.init) { c.blocks.minWords = v }
    return c
}

final class LogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [PipelineLog] = []
    func add(_ x: PipelineLog) { lock.withLock { _items.append(x) } }
    var items: [PipelineLog] { lock.withLock { _items } }
}

let command = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
do {
    switch command {
    case "asr": try await runASR()
    case "mt": try await runMT()
    case "vad": try await runVAD()
    case "pipeline": try await runPipeline()
    default:
        stderr("commands: asr, mt, vad, pipeline")
        exit(2)
    }
} catch {
    stderr("error: \(error)")
    exit(1)
}
