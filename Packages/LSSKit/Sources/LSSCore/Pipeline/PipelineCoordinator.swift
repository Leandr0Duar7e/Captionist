import Foundation

/// Wires audio → VAD gate + ASR → sanitizer → block segmenter → (scheduler) → presenter → overlay.
///
/// Only finished blocks are shown, one at a time (D-31). One long-lived pump task feeds the engines
/// (ARCHITECTURE §3). Captions are published at most 15 times per second from a ticker, which also
/// applies the time cap, the minimum display time and the fade.
public actor PipelineCoordinator {
    public struct Configuration: Sendable {
        public var source: Language
        public var mode: CaptionMode
        public var blocks = BlockPolicy()
        public var publishInterval: Duration = .milliseconds(66)
        /// Silence after which the speech engine context is reset (VAD-04).
        public var resetAfterSilence: Double = 4.0
        /// Silence after which the open block is translated in the background, so the translation is
        /// ready when the pause closes it (D-33). Used only if the text is exactly the same then.
        public var speculateAfter: Double = 0.15
        /// Head-start mode (D-34): playback is delayed by this much, so a block is held until its
        /// first word is heard. nil: show blocks as soon as they are ready.
        public var playbackDelay: Double?
        /// How long before arriving from the recognizer a word started being spoken (≈ ASR lag).
        public var spokenBeforeArrival: Double = 0.6

        public init(source: Language, mode: CaptionMode) {
            self.source = source
            self.mode = mode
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
    private var segmenter: BlockSegmenter
    private var presenter = BlockPresenter()
    private var cutThisPause = false
    private var speculatedThisPause = false
    /// Latest tentative words (sanitized), the word a pause would finalize.
    private var tentative: [String] = []
    private var lastPublished = CaptionState.empty
    /// Block index → when its first word is heard (head-start mode only).
    private var heardAt: [Int: Double] = [:]
    private var tasks: [Task<Void, Never>] = []
    private var didResetForSilence = false
    private let started = ContinuousClock.now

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
        segmenter = BlockSegmenter(policy: config.blocks, language: config.source)
        if case .translate(let target) = config.mode, let plan {
            scheduler = TranslationScheduler(plan: plan, source: config.source, target: target)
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
        tasks.append(Task { await self.pump(stream) })
        tasks.append(Task { await self.ticker() })
        onEvent(.started)
    }

    public func stop() async {
        for task in tasks { task.cancel() }
        tasks = []
        await audio.stop()
        await scheduler?.stop()
        await onCaption(.empty)
        onEvent(.stopped)
    }

    // MARK: - Pump

    private func pump(_ stream: AsyncStream<[Float]>) async {
        for await block in stream {
            if Task.isCancelled { break }
            await process(block)
        }
        await handle((try? await speech.flush()) ?? TranscriptUpdate(), endOfStream: true)
        onEvent(.audioEnded)
    }

    func process(_ block: [Float]) async {
        if let vad, let probs = try? await vad.process(block) {
            _ = gate.feed(probs)
        }
        do {
            let t0 = ContinuousClock.now
            let update = try await speech.feed(block)
            let ms = (ContinuousClock.now - t0).milliseconds
            if !update.isEmpty { onEvent(.asr(ms: ms, words: update.newStable.count)) }
            await handle(update)
        } catch {
            onEvent(.error("speech: \(error)"))
        }
        guard vad != nil else { return }
        let silence = gate.silenceDuration
        if silence >= config.speculateAfter, silence < config.blocks.pause, !speculatedThisPause {
            speculatedThisPause = true
            if let scheduler, let text = segmenter.textIfPauseCloses(adding: tentative) {
                await scheduler.speculate(text)
            }
        }
        if silence < config.speculateAfter { speculatedThisPause = false }
        if silence >= config.blocks.pause {
            // The speaker paused: pending words are final (checked on every block, since the
            // recognizer can deliver the last word after the pause began), and the open block may close.
            await handle(await speech.finalizePending())
            if cutThisPause, !segmenter.open.isEmpty {
                await closed(segmenter.closeAll())  // words that arrived after this pause closed a block
            } else {
                let blocks = segmenter.pause(silence: silence)
                if !blocks.isEmpty { cutThisPause = true }
                await closed(blocks)
            }
        } else {
            cutThisPause = false
        }
        if silence >= config.resetAfterSilence {
            if !didResetForSilence {
                didResetForSilence = true
                await closed(segmenter.closeAll())
                await speech.reset()
            }
        } else {
            didResetForSilence = false
        }
    }

    private func handle(_ raw: TranscriptUpdate, endOfStream: Bool = false) async {
        var words = displayable(sanitizer.removeBlockedPhrases(sanitizer.cleanWords(raw.newStable)))
        if vad != nil && !gate.allowsWords { words = [] }
        if !raw.isEmpty {
            tentative = displayable(sanitizer.removeBlockedPhrases(sanitizer.cleanWords(raw.tentative)))
        }
        if !words.isEmpty {
            onEvent(.words(words))
            await closed(segmenter.append(words, now: now))
        }
        if !raw.isEmpty, gate.allowsWords || vad == nil {
            await closed(segmenter.peek(growing: tentative.first))
        }
        if endOfStream { await closed(segmenter.closeAll()) }
    }

    /// Closed blocks go to the screen (transcribe) or to the translator (translate).
    private func closed(_ blocks: [Clause]) async {
        guard !blocks.isEmpty else { return }
        for b in blocks { onEvent(.block(index: b.index, text: b.text)) }
        if let delay = config.playbackDelay {
            for b in blocks { heardAt[b.index] = b.firstWordAt - config.spokenBeforeArrival + delay }
        }
        switch config.mode {
        case .transcribe:
            for b in blocks {
                presenter.add(
                    index: b.index, text: b.text, now: now, notBefore: heardAt.removeValue(forKey: b.index) ?? 0)
            }
        case .translate:
            await scheduler?.submit(clauses: blocks)
        }
    }

    /// S6: no invisible or direction-changing characters in displayed words.
    private func displayable(_ words: [String]) -> [String] {
        words.map(DisplaySanitizer.clean).filter { !$0.isEmpty }
    }

    private func consumeTranslations(_ scheduler: TranslationScheduler) async {
        for await output in scheduler.outputs {
            onEvent(.translation(output))
            if case .committed(let index, let text) = output {
                presenter.add(index: index, text: text, now: now, notBefore: heardAt.removeValue(forKey: index) ?? 0)
            }
        }
    }

    // MARK: - Publishing

    private func ticker() async {
        while !Task.isCancelled {
            await closed(segmenter.tick(now: now))
            presenter.advance(now: now)
            let state = presenter.state(now: now)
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
