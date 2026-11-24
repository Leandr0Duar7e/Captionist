import Foundation

/// Wires audio → VAD gate + ASR → sanitizer → unit cutter → (translator) → subtitle timer → overlay
/// (v0.5 quality mode, research/20 WP5–7).
///
/// Sound is heard `playbackDelay` s after capture (the delay driver). Words carry their audio times;
/// the cutter makes translation units that can be translated before they are heard (strict sync),
/// and the timer shows each subtitle when its first word is heard. A drain task stamps every captured
/// block on arrival, so word times map to the wall clock even while a slow decode makes blocks queue.
public actor PipelineCoordinator {
    public struct Configuration: Sendable {
        public var source: Language
        public var mode: CaptionMode
        public var publishInterval: Duration = .milliseconds(33)
        /// Silence after which the speech engine context is reset (VAD-04).
        public var resetAfterSilence: Double = 4.0
        /// Sound is heard this long after capture (the delay driver, D-34). nil = 0 (diagnostics).
        public var playbackDelay: Double?
        /// Unit cutter budget: the speech engine's commit lag (from `EngineMatrix`) and translation time.
        public var asrLag: Double
        public var mtBudget: Double = 0.8
        /// Most audio that may wait for the speech engine (s). Beyond it the oldest is dropped and the
        /// engine restarts on the newest audio, so memory stays bounded and captions don't drift late
        /// when decoding is slower than real time (RT-02, S7).
        public var maxBacklog: Double = 3
        /// Translation deadline before the fallback engine is used.
        public var mtDeadline: Duration = .milliseconds(1500)

        public init(source: Language, mode: CaptionMode) {
            self.source = source
            self.mode = mode
            asrLag = EngineMatrix.speech(for: source).commitLag
        }
    }

    public typealias CaptionSink = @Sendable (CaptionState) async -> Void
    public typealias EventSink = @Sendable (PipelineEvent) -> Void

    private let config: Configuration
    private let audio: any AudioSource
    private let speech: any SpeechEngine
    private let vad: (any VoiceActivityDetector)?
    private let scheduler: TranslationScheduler?
    private let onCaption: CaptionSink
    private let onEvent: EventSink

    private var sanitizer = TextSanitizer()
    private var gate = SpeechGate()
    private var cutter: UnitCutter
    private var timer = SubtitleTimer()
    private var nextUnit = 0
    /// Unit index → heard start/end (pipeline clock), until its translation arrives.
    private var unitTimes: [Int: (start: Double, end: Double)] = [:]
    private var lastPublished = CaptionState.empty
    /// Heard-time windows whose sound was cut (player paused): no subtitles there.
    private var cutWindows: [ClosedRange<Double>] = []
    private var tasks: [Task<Void, Never>] = []
    private var didResetForSilence = false
    /// Exact digital silence in the capture (a paused player sends zeros): seconds so far.
    private var zeroRun = 0.0
    /// Sound before it (seconds; gaps shorter than `pauseSilence` do not break it).
    private var soundRun = 0.0
    /// Exact zeros for this long after sound = the player paused (WP11)…
    static let pauseSilence = 0.4
    /// …but only after this much sound: a notification chime also ends in zeros, and cutting it
    /// meant it was never heard (user test 11-24).
    static let pauseAfterSound = 2.0
    /// Starts true: silence before any sound (captions on before pressing play) is not a pause.
    private var reportedSilent = true
    private let started = ContinuousClock.now

    // Clock mapping: samples that arrived from capture, and when the latest block arrived.
    private var arrivedSamples = 0
    private var arrivedAt = 0.0
    /// Samples fed to the speech engine, and the feed position of its last reset (engine time 0).
    /// Only for mapping engine time to the wall clock; the engine clock itself is `engineNow`.
    private var fedSamples = 0
    private var engineOrigin = 0
    /// The engine clock, as the engine reports it in every update (one clock, owned by the engine).
    private var engineNow = 0.0
    private var pumpTask: Task<Void, Never>?
    // Bounded queue between the drain (stamps arrival) and the pump (feeds the engine).
    private var queue: [[Float]] = []
    private var queuedSamples = 0
    private var queueEnded = false
    private var wakePump: CheckedContinuation<Void, Never>?
    /// Audio was dropped: the engine must restart on the newest audio before its next feed.
    private var restartEngine = false
    /// Most audio ever waiting (s), for tests and diagnostics.
    public private(set) var maxQueuedSeconds = 0.0
    static let rate = 16_000.0

    public init(
        config: Configuration, audio: any AudioSource, speech: any SpeechEngine,
        vad: (any VoiceActivityDetector)?, plan: TranslationPlan?,
        onCaption: @escaping CaptionSink, onEvent: @escaping EventSink = { _ in }
    ) {
        self.config = config
        self.audio = audio
        self.speech = speech
        self.vad = vad
        self.onCaption = onCaption
        self.onEvent = onEvent
        cutter = UnitCutter(
            language: config.source,
            config: .init(delay: config.playbackDelay ?? 0, asrLag: config.asrLag, mtBudget: config.mtBudget))
        if case .translate(let target) = config.mode, let plan {
            scheduler = TranslationScheduler(
                plan: plan, source: config.source, target: target, deadline: config.mtDeadline)
        } else {
            scheduler = nil
        }
    }

    /// Starts capture; engines must already be loaded and warmed up.
    public func start() async throws {
        let stream = try await audio.start()
        if let scheduler {
            await scheduler.start()
            tasks.append(Task { await self.consumeTranslations(scheduler) })
        }
        tasks.append(
            Task {
                for await block in stream { await self.enqueue(block) }
                await self.endQueue()
            })
        pumpTask = Task { await self.pump() }
        tasks.append(Task { await self.ticker() })
        onEvent(.started)
    }

    /// Stops capture and waits for the last decode, so a reused engine is never driven by two
    /// pipelines at once.
    public func stop() async {
        for task in tasks { task.cancel() }
        tasks = []
        await audio.stop()  // ends the block stream; the pump flushes the engine and returns
        pumpTask?.cancel()
        await pumpTask?.value
        pumpTask = nil
        await scheduler?.stop()
        await onCaption(.empty)
        onEvent(.stopped)
    }

    /// The player paused and the delayed sound was cut: what would have been heard in the next
    /// `playbackDelay` s never will be, so its subtitles are dropped too (v0.5 WP11).
    public func cutPendingSound() {
        let t = now
        cutWindows.append(t...(t + (config.playbackDelay ?? 0)))
        if cutWindows.count > 8 { cutWindows.removeFirst() }
        timer.drop(heardIn: t...(t + (config.playbackDelay ?? 0)))
    }

    private func isCut(_ heard: Double) -> Bool { cutWindows.contains { $0.contains(heard) } }

    // MARK: - Pump

    private func arrived(_ count: Int) {
        arrivedSamples += count
        arrivedAt = now
    }

    /// Pipeline-clock time at which engine time `t` (s since the engine's last reset) is heard.
    private func heard(_ t: Double) -> Double {
        let sample = Double(engineOrigin) + t * Self.rate
        let captured = arrivedAt - (Double(arrivedSamples) - sample) / Self.rate
        return captured + (config.playbackDelay ?? 0)
    }

    /// A captured block arrives: stamp it, queue it, and drop the oldest beyond `maxBacklog`.
    private func enqueue(_ block: [Float]) {
        arrived(block.count)
        queue.append(block)
        queuedSamples += block.count
        // Never trap: an unlimited (infinite) or absurd backlog means no cap.
        let seconds = config.maxBacklog
        let cap = seconds.isFinite && seconds < 86_400 ? Int(max(0, seconds) * Self.rate) : Int.max
        var dropped = 0
        while queuedSamples > cap, queue.count > 1 {
            let old = queue.removeFirst()
            queuedSamples -= old.count
            dropped += old.count
        }
        if dropped > 0 {
            fedSamples += dropped  // they count as fed: the wall-clock mapping stays exact
            restartEngine = true
            onEvent(.backlogDropped(seconds: Double(dropped) / Self.rate))
        }
        maxQueuedSeconds = max(maxQueuedSeconds, Double(queuedSamples) / Self.rate)
        wakePump?.resume()
        wakePump = nil
    }

    private func endQueue() {
        queueEnded = true
        wakePump?.resume()
        wakePump = nil
    }

    private func nextBlock() async -> [Float]? {
        while queue.isEmpty {
            if queueEnded || Task.isCancelled { return nil }
            await withCheckedContinuation { wakePump = $0 }
        }
        let b = queue.removeFirst()
        queuedSamples -= b.count
        return b
    }

    private func pump() async {
        while let block = await nextBlock() {
            if Task.isCancelled { break }
            if restartEngine {
                // Audio was skipped: finish what the engine heard, then restart it at the newest audio.
                restartEngine = false
                await flushSpeech()
                await speech.reset()
                engineOrigin = fedSamples
                engineNow = 0
            }
            await process(block)
        }
        await flushSpeech()
        onEvent(.audioEnded)
    }

    func process(_ block: [Float]) async {
        // v0.5 WP11: a paused player sends exact zeros. Report it (no text, no levels) after 0.4 s.
        let seconds = Double(block.count) / Self.rate
        if block.allSatisfy({ abs($0) < 1e-6 }) {
            zeroRun += seconds
            if zeroRun >= Self.pauseSilence {
                if !reportedSilent {
                    reportedSilent = true
                    if soundRun >= Self.pauseAfterSound { onEvent(.digitalSilence(true)) }
                }
                soundRun = 0
            }
        } else {
            zeroRun = 0
            soundRun += seconds
            if reportedSilent {
                reportedSilent = false
                onEvent(.digitalSilence(false))
            }
        }
        if let vad {
            do {
                _ = gate.feed(try await vad.process(block))
            } catch {
                // Never let a failing VAD silence the captions: treat the block as speech.
                _ = gate.feed([1])
                onEvent(.error("vad: \(error)"))
            }
        }
        fedSamples += block.count
        do {
            let t0 = ContinuousClock.now
            let update = try await speech.feed(block)
            let ms = (ContinuousClock.now - t0).milliseconds
            if !update.isEmpty { onEvent(.asr(ms: ms, words: update.words.count)) }
            await handle(update)
        } catch {
            onEvent(.error("speech: \(error)"))
        }
        await emit(cutter.tick(now: engineNow))
        guard vad != nil else { return }
        if gate.silenceDuration >= config.resetAfterSilence {
            if !didResetForSilence {
                didResetForSilence = true
                await flushSpeech()
                await speech.reset()
                engineOrigin = fedSamples
                engineNow = 0
            }
        } else {
            didResetForSilence = false
        }
    }

    /// End of stream or a context reset: the engine's last words, then everything the cutter holds.
    private func flushSpeech() async {
        do {
            await handle(try await speech.flush())
        } catch {
            onEvent(.error("speech flush: \(error)"))
        }
        await emit(cutter.flush())
    }

    private func handle(_ update: TranscriptUpdate) async {
        engineNow = update.now
        guard !update.words.isEmpty else { return }
        var words = clean(update.words)
        if vad != nil && !gate.allowsWords { words = [] }
        guard !words.isEmpty else { return }
        onEvent(.words(words.map(\.text)))
        await emit(cutter.add(words))
    }

    /// Sanitizer (VAD-02, S6) word by word, keeping each word's times.
    private func clean(_ words: [TimedWord]) -> [TimedWord] {
        let cleaned = words.compactMap { w -> TimedWord? in
            guard let c = sanitizer.cleanWord(w.text).map(DisplaySanitizer.clean), !c.isEmpty else { return nil }
            return TimedWord(c, start: w.start, end: w.end)
        }
        let kept = sanitizer.removeBlockedPhrases(cleaned.map(\.text))
        guard kept.count != cleaned.count else { return cleaned }
        var out: [TimedWord] = []
        var j = 0
        for w in cleaned where j < kept.count && kept[j] == w.text {
            out.append(w)
            j += 1
        }
        return out
    }

    /// Cut units go to the screen (transcribe) or to the translator (translate).
    private func emit(_ units: [UnitCutter.Unit]) async {
        guard !units.isEmpty else { return }
        var clauses: [Clause] = []
        for u in units {
            let index = nextUnit
            nextUnit += 1
            let times = (heard(u.start), heard(u.end))
            onEvent(.block(index: index, text: u.text))
            onEvent(.unitTimes(index: index, heardStart: times.0, heardEnd: times.1, whole: u.whole))
            switch config.mode {
            case .transcribe:
                timer.add(index: index, text: isCut(times.0) ? "" : u.text, start: times.0, end: times.1, now: now)
            case .translate:
                unitTimes[index] = times
                clauses.append(Clause(index: index, text: u.text))
            }
        }
        if !clauses.isEmpty { await scheduler?.submit(clauses: clauses) }
    }

    private func consumeTranslations(_ scheduler: TranslationScheduler) async {
        for await output in scheduler.outputs {
            onEvent(.translation(output))
            if case .committed(let index, let text) = output {
                let t = unitTimes.removeValue(forKey: index) ?? (now, now)
                timer.add(index: index, text: isCut(t.start) ? "" : text, start: t.start, end: t.end, now: now)
            }
        }
    }

    // MARK: - Publishing

    private func ticker() async {
        while !Task.isCancelled {
            let state = timer.state(now: now)
            if state != lastPublished {
                lastPublished = state
                onEvent(.shown(state.lines.joined(separator: " ")))
                await onCaption(state)
            }
            try? await Task.sleep(for: config.publishInterval)
        }
    }

    private var now: Double { (ContinuousClock.now - started).seconds }
}

/// S7: `.words`, `.block`, `.translation` and `.shown` carry what was said. The app must never log
/// or store them (check-security.sh SEC-06); only lss-diagnose writes them, under bench/results.
public enum PipelineEvent: Sendable {
    case started, stopped, audioEnded
    case asr(ms: Double, words: Int)
    case words([String])
    /// A block closed (source text).
    case block(index: Int, text: String)
    case translation(SchedulerOutput)
    /// The capture became exact digital silence (true) or sound came back (false).
    case digitalSilence(Bool)
    /// Decoding fell behind and this much of the oldest queued audio was skipped (no content).
    case backlogDropped(seconds: Double)
    /// A unit's planned display window on the pipeline clock (no text).
    case unitTimes(index: Int, heardStart: Double, heardEnd: Double, whole: Bool)
    /// The overlay changed to this text ("" when it cleared).
    case shown(String)
    case error(String)
}

extension Duration {
    public var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
    public var milliseconds: Double { seconds * 1000 }
}
