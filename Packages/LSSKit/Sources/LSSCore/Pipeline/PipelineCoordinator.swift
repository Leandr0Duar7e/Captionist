import Foundation

/// Wires audio → VAD gate + ASR → sanitizer → (segmenter → scheduler) → stabilizer → overlay.
///
/// One long-lived pump task feeds the engines (ARCHITECTURE §3). Captions are published at most
/// 15 times per second from a ticker, which also applies the fade.
public actor PipelineCoordinator {
    public struct Configuration: Sendable {
        public var source: Language
        public var mode: CaptionMode
        public var maxClauseWords = 8
        public var draftCap = 16
        public var publishInterval: Duration = .milliseconds(66)
        /// Silence after which the speech engine context is reset (VAD-04).
        public var resetAfterSilence: Double = 4.0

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
    private var segmenter: ClauseSegmenter
    private var stabilizer = CaptionStabilizer()
    private var committedClauses = Set<Int>()
    private var lastPublished = CaptionState.empty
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
        segmenter = ClauseSegmenter(maxWords: config.maxClauseWords)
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
        if let update = try? await speech.flush() { await handle(update, endOfStream: true) }
        onEvent(.audioEnded)
    }

    func process(_ block: [Float]) async {
        var utteranceEnded = false
        if let vad, let probs = try? await vad.process(block) {
            utteranceEnded = gate.feed(probs)
        }
        do {
            let t0 = ContinuousClock.now
            var update = try await speech.feed(block)
            let ms = (ContinuousClock.now - t0).milliseconds
            if !update.isEmpty { onEvent(.asr(ms: ms, words: update.newStable.count)) }
            if utteranceEnded { update.endOfUtterance = true }
            await handle(update, endOfStream: false)
        } catch {
            onEvent(.error("speech: \(error)"))
        }
        if vad != nil, gate.silenceDuration >= config.resetAfterSilence {
            if !didResetForSilence {
                didResetForSilence = true
                await speech.reset()
            }
        } else {
            didResetForSilence = false
        }
    }

    private func handle(_ raw: TranscriptUpdate, endOfStream: Bool) async {
        guard !raw.isEmpty else { return }
        var update = raw
        update.newStable = displayable(sanitizer.removeBlockedPhrases(sanitizer.cleanWords(update.newStable)))
        update.tentative = displayable(sanitizer.removeBlockedPhrases(sanitizer.cleanWords(update.tentative)))
        if vad != nil && !gate.allowsWords {
            update.newStable = []
            update.tentative = []
        }
        if endOfStream { update.endOfUtterance = true }
        guard !update.isEmpty else { return }
        if !update.newStable.isEmpty { onEvent(.words(update.newStable)) }

        switch config.mode {
        case .transcribe:
            stabilizer.applyTranscript(update, now: now)
        case .translate:
            guard let scheduler else { return }
            let closed = segmenter.append(update.newStable, endOfUtterance: update.endOfUtterance)
            let firstPending = (0..<segmenter.clauses.count).first { !committedClauses.contains($0) }
            let from =
                scheduler.isSplitPlan
                ? segmenter.draftStart(firstPendingClause: firstPending, cap: config.draftCap)
                : segmenter.unitStart
            let draftWords = Array(segmenter.words[min(from, segmenter.words.count)...]) + update.tentative
            let fromClause = segmenter.clauseIndex(ofWord: from)
            if !closed.isEmpty { await scheduler.submit(clauses: closed) }
            await scheduler.submitDraft(fromClause: fromClause, text: draftWords.joined(separator: " "))
        }
    }

    /// S6: no invisible or direction-changing characters in displayed words.
    private func displayable(_ words: [String]) -> [String] {
        words.map(DisplaySanitizer.clean).filter { !$0.isEmpty }
    }

    private func consumeTranslations(_ scheduler: TranslationScheduler) async {
        for await output in scheduler.outputs {
            if case .committed(let clause, _) = output { committedClauses.insert(clause) }
            onEvent(.translation(output))
            stabilizer.applyTranslation(output, now: now)
        }
    }

    // MARK: - Publishing

    private func ticker() async {
        while !Task.isCancelled {
            let state = stabilizer.state(now: now)
            if state != lastPublished {
                lastPublished = state
                await onCaption(state)
            }
            try? await Task.sleep(for: config.publishInterval)
        }
    }

    private var now: Double { (ContinuousClock.now - started).seconds }
}

public enum PipelineEvent: Sendable {
    case started, stopped, audioEnded
    case asr(ms: Double, words: Int)
    case words([String])
    case translation(SchedulerOutput)
    case error(String)
}

extension TranslationScheduler {
    nonisolated var isSplitPlan: Bool { planIsSplit }
}

extension Duration {
    public var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
    public var milliseconds: Double { seconds * 1000 }
}
