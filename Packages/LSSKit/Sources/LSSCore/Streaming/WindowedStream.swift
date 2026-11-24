import Foundation

/// The windowed recognition loop every speech engine shares (v0.5, D-38/D-47): keeps the last
/// `window` s of 16 kHz audio, says when the next window is due (every `hop` s, never sooner than the
/// last decode took), turns a decoded window's words into committed words (`WindowCommitter`), and owns
/// the engine clock: times are seconds since the last `reset()`.
///
/// An engine only supplies `decode(window) -> [TimedWord]` (absolute times). Everything else (buffer,
/// schedule, trimming, clock, commit, flush) lives here once, for every language.
public struct WindowedStream: Sendable {
    /// Per-engine values live in `EngineMatrix.speech(for:)`, nowhere else.
    public struct Config: Equatable, Sendable {
        public var window: Double
        public var hop: Double
        public var rightContext: Double
        public var seamTolerance: Double
        public var sampleRate = 16_000

        public init(window: Double, hop: Double, rightContext: Double, seamTolerance: Double) {
            self.window = window
            self.hop = hop
            self.rightContext = rightContext
            self.seamTolerance = seamTolerance
        }
    }

    /// Audio to decode and where it sits on the engine clock.
    public struct Window: Sendable {
        public var samples: [Float]
        /// Seconds since the last reset.
        public var start: Double
        public var end: Double
        public var isLast: Bool
    }

    public let config: Config
    private var committer: WindowCommitter
    private var audio: [Float] = []
    private var audioOffset = 0  // absolute sample index of audio[0]
    private var nextDecodeAt: Int

    public init(_ config: Config) {
        self.config = config
        committer = WindowCommitter(rightContext: config.rightContext, seamTolerance: config.seamTolerance)
        nextDecodeAt = Int(config.hop * Double(config.sampleRate))
    }

    private var total: Int { audioOffset + audio.count }
    private var windowSamples: Int { Int(config.window * Double(config.sampleRate)) }

    /// Seconds of audio received since the last reset.
    public var now: Double { Double(total) / Double(config.sampleRate) }

    /// Adds audio; returns the window to decode if one is due.
    public mutating func append(_ samples: [Float]) -> Window? {
        audio.append(contentsOf: samples)
        guard total >= nextDecodeAt else { return nil }
        return window(isLast: false)
    }

    /// The final window (end of stream), if any audio was received.
    public mutating func finalWindow() -> Window? {
        total > 0 ? window(isLast: true) : nil
    }

    /// The decoded window's words (absolute times) → what to show. `seconds`: how long decoding took,
    /// so a decode slower than the hop never builds a backlog.
    public mutating func commit(_ words: [TimedWord], of window: Window, decodeSeconds seconds: Double)
        -> TranscriptUpdate
    {
        let r = committer.process(words, windowEnd: window.end, isLast: window.isLast)
        let rate = Double(config.sampleRate)
        nextDecodeAt = total + max(Int(config.hop * rate), Int(seconds * 1.1 * rate))
        trim()
        return TranscriptUpdate(words: r.committed, tentative: r.tentative.map(\.text), now: now)
    }

    /// Drops all audio and context and restarts the clock at 0 (the SpeechEngine contract).
    public mutating func reset() {
        audio = []
        audioOffset = 0
        nextDecodeAt = Int(config.hop * Double(config.sampleRate))
        committer.reset()
    }

    private func window(isLast: Bool) -> Window {
        let end = total
        let start = max(0, end - windowSamples)
        let rate = Double(config.sampleRate)
        return Window(
            samples: Array(audio[(start - audioOffset)..<(end - audioOffset)]),
            start: Double(start) / rate, end: Double(end) / rate, isLast: isLast)
    }

    private mutating func trim() {
        let drop = total - windowSamples - audioOffset
        if drop > config.sampleRate {
            audio.removeFirst(drop)
            audioOffset += drop
        }
    }
}
