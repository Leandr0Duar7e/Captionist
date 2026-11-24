// lss-diagnose: runs engines and the full pipeline on recorded files (TEST-PLAN L2/L3).
//
//   lss-diagnose asr --lang en|pt-BR|pt-PT|sv --file X.wav [--realtime] [--out report.json]
//   lss-diagnose mt --src en --tgt pt-PT --engine appleLowLatency|appleHighFidelity|miLMMT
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

func language(_ code: String?) -> Language? { code.flatMap(Language.init(code:)) }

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
}

/// `units --lang pt-PT --words X.words.json [--delay 5] [--lag 2.1] [--mt 0.8] [--qsim] [--out tasks.jsonl]`:
/// cuts bench word timings ([word, start, end] per entry) with UnitCutter, fed online in commit order
/// (each word committed at its end + lag), and prints qsim-style stats.
func runUnits() throws {
    guard let lang = language(arg("lang")), let file = arg("words") else {
        stderr("usage: units --lang pt-PT --words X.words.json [--delay 5] [--lag 2.1] [--mt 0.8] [--qsim]")
        exit(2)
    }
    let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file))) as? [[Any]] ?? []
    let words = raw.compactMap { r -> TimedWord? in
        guard r.count == 3, let t = r[0] as? String, let s = (r[1] as? NSNumber)?.doubleValue,
            let e = (r[2] as? NSNumber)?.doubleValue
        else { return nil }
        return TimedWord(t, start: s, end: e)
    }
    let cfg = UnitCutter.Config(
        delay: Double(arg("delay") ?? "") ?? 5, asrLag: Double(arg("lag") ?? "") ?? 2.1,
        mtBudget: Double(arg("mt") ?? "") ?? 0.8)
    var cutter = UnitCutter(language: lang, config: cfg)
    cutter.preferPhraseEnd = !flag("qsim")
    var units: [UnitCutter.Unit] = []
    // Online replay: a 20 ms clock; words are committed at end + lag.
    var next = 0
    var t = 0.0
    let endT = (words.last?.end ?? 0) + cfg.asrLag + 1
    while t < endT {
        var batch: [TimedWord] = []
        while next < words.count, words[next].end + cfg.asrLag <= t {
            batch.append(words[next])
            next += 1
        }
        if !batch.isEmpty { units += cutter.add(batch) }
        units += cutter.tick(now: t)
        t += 0.02
    }
    units += cutter.flush()
    let whole = units.filter(\.whole).count
    let late = units.filter { $0.end + cfg.asrLag + cfg.mtBudget > $0.start + cfg.delay + 1e-6 }.count
    print(
        "\(units.count) units, \(Int((100 * Double(whole) / Double(max(units.count, 1))).rounded()))% whole sentences, "
            + String(format: "%.1f", Double(words.count) / Double(max(units.count, 1))) + " words/unit, \(late) late")
    if let out = arg("out") {
        let lines = units.map { u in
            String(
                data: try! JSONSerialization.data(withJSONObject: ["text": u.text, "start": u.start, "end": u.end]),
                encoding: .utf8)!
        }
        try (lines.joined(separator: "\n") + "\n").write(toFile: out, atomically: true, encoding: .utf8)
    }
}

/// Diagnostics only (never in the app): a Whisper model from bench/models (not hash-checked) via
/// `--whisper-model PATH`, with optional `--window S` (seconds per decoded window).
func experimentalWhisper(_ lang: Language) -> (any SpeechEngine)? {
    guard let m = arg("whisper-model") else { return nil }
    let url = URL(fileURLWithPath: m).standardizedFileURL.resolvingSymlinksInPath()
    let root =
        ModelRegistry.projectRoot.appendingPathComponent("bench/models").standardizedFileURL
        .resolvingSymlinksInPath().path + "/"
    guard url.path.hasPrefix(root) else {
        stderr("--whisper-model must be under bench/models")
        exit(2)
    }
    var config = EngineMatrix.speech(for: lang).stream
    if let w = arg("window").flatMap(Double.init), (5...30).contains(w) { config.window = w }
    return WindowedSpeechEngine(decoder: WhisperDecoder(modelPath: url, language: lang), config: config)
}

func runASR() async throws {
    guard let lang = language(arg("lang")), let file = arg("file") else {
        stderr("usage: asr --lang en|pt-BR|pt-PT|sv --file X.wav [--realtime] [--out report.json]")
        exit(2)
    }
    let factory = try EngineFactory()
    try factory.registry.verify(EngineFactory.requiredModels(source: lang, target: nil))
    let t0 = ContinuousClock.now
    let engine: any SpeechEngine
    if let e = experimentalWhisper(lang) {
        engine = e
    } else if arg("engine") == "nemotron-unified" {
        // Diagnostics only: Nemotron Unified for any language with a prompt slot (e.g. Swedish).
        try factory.registry.verify([.nemotronUnified])
        let config = EngineMatrix.speech(for: .english).stream
        engine = WindowedSpeechEngine(
            decoder: NemotronUnifiedDecoder(
                modelDir: try factory.registry.nemotronUnified(), language: lang, windowSeconds: config.window),
            config: config)
    } else {
        engine = try factory.speechEngine(for: lang)
    }
    try await engine.load()
    try await engine.warmUp()
    let loadSeconds = (ContinuousClock.now - t0).seconds
    let samples = try FileAudioSource.readMono16k(URL(fileURLWithPath: file))
    let realtime = flag("realtime")
    let block = 320  // 20 ms
    var stable: [String] = []
    var tentative: [String] = []
    var updates: [Update] = []
    var feedMs: [Double] = []
    var lags: [Double] = []  // --realtime: wall time at commit minus the word's end (s)
    let start = ContinuousClock.now
    var i = 0
    var k = 0
    while i < samples.count {
        let chunk = Array(samples[i..<min(i + block, samples.count)])
        let f0 = ContinuousClock.now
        let u = try await engine.feed(chunk)
        feedMs.append((ContinuousClock.now - f0).milliseconds)
        if !u.isEmpty {
            // Commit lag = when the word is out minus when it ended. Realtime: wall clock. Otherwise
            // (fast runs) estimated as audio fed so far + this call's decode time.
            let now =
                realtime
                ? (ContinuousClock.now - start).seconds
                : Double(i + chunk.count) / 16_000 + (feedMs.last ?? 0) / 1000
            lags += u.words.map { now - $0.end }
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
    if let w = engine as? WindowedSpeechEngine {
        let ms = await w.decodeMs
        stderr(
            "\(engine.id) decode p50 \(String(format: "%.0f", percentile(ms, 0.5))) ms p90 \(String(format: "%.0f", percentile(ms, 0.9))) ms per window"
        )
    }
    if !lags.isEmpty {
        stderr(
            "commit lag (word out - word end): p50 \(String(format: "%.2f", percentile(lags, 0.5))) s p90 \(String(format: "%.2f", percentile(lags, 0.9))) s max \(String(format: "%.2f", lags.max() ?? 0)) s"
        )
    }
    print(finalText)
    if let out = arg("out") {
        let report = Report(
            engine: "lss-\(engine.id)", language: lang.rawValue, file: file,
            audioSeconds: Double(samples.count) / 16000,
            realtime: realtime, loadSeconds: loadSeconds, processSeconds: processSeconds, finalText: finalText,
            updates: updates, words: [])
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
            "usage: mt --src en --tgt pt-PT --engine appleLowLatency|appleHighFidelity|miLMMT (--text T | --tasks F --out O)"
        )
        exit(2)
    }
    let factory = try EngineFactory()
    switch id {
    case .miLMMT: try factory.registry.verify([.miLMMT])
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
    let speech = try experimentalWhisper(src) ?? factory.speechEngine(for: src)
    let vad = try factory.vad()
    let t0 = ContinuousClock.now
    try await speech.load()
    try await speech.warmUp()
    try await vad.load()
    var plan: TranslationPlan?
    if case .translate(let target) = mode {
        plan = try await factory.preparedPlan(from: src, to: target)
        if let plan { stderr("plan: \(plan.commit.id), fallback \(plan.fallback?.id ?? "-")") }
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
            case .unitTimes(let i, let s, let e, let whole):
                // pipeline clock ≈ this log's clock (both start within ms of each other)
                log.add(PipelineLog(t: t, kind: "unit#\(i)", text: "\(s) \(e) \(whole)"))
            case .error(let e): stderr("error: \(e)")
            case .backlogDropped(let sec): stderr("backlog dropped \(String(format: "%.2f", sec)) s")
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

/// The app's configuration with a simulated playback delay (file audio is "heard" --delay s after it
/// is read; default 5, as the driver). Overrides: --delay S --lag S --mt S.
func pipelineConfig(_ src: Language, _ mode: CaptionMode) -> PipelineCoordinator.Configuration {
    var c = PipelineCoordinator.Configuration(source: src, mode: mode)
    c.playbackDelay = arg("delay").flatMap(Double.init) ?? 5
    if let v = arg("lag").flatMap(Double.init) { c.asrLag = v }
    // --fast reads the file faster than real time on purpose: never drop audio for that.
    if flag("fast") { c.maxBacklog = .infinity }
    if let v = arg("mt").flatMap(Double.init) { c.mtBudget = v }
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
    case "units": try runUnits()
    case "playing":
        // WP8 check: processes running audio output and how the offer rules classify them.
        for (pid, b) in PlaybackMonitor.runningOutput(includeUnbundled: flag("all")) {
            print(pid, b, PlaybackDetector.videoApp(b)?.name ?? "(no offer)")
        }
    case "mt": try await runMT()
    case "vad": try await runVAD()
    case "pipeline": try await runPipeline()
    default:
        stderr("commands: asr, units, mt, vad, pipeline")
        exit(2)
    }
} catch {
    stderr("error: \(error)")
    exit(1)
}
