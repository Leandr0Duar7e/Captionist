import Foundation

/// A word from a speech engine with its audio time in seconds since the engine's last `reset()`.
public struct TimedWord: Equatable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double

    public init(_ text: String, start: Double = 0, end: Double = 0) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// One update from a speech engine (every engine is windowed, `WindowedSpeechEngine`).
///
/// `words` are committed: they never change once emitted. `tentative` is the current guess after
/// them (diagnostics only; nothing provisional is shown, D-31). `now` is the engine clock: seconds
/// of audio received since the last `reset()`.
public struct TranscriptUpdate: Equatable, Sendable {
    public var words: [TimedWord]
    public var tentative: [String]
    public var now: Double

    public init(words: [TimedWord] = [], tentative: [String] = [], now: Double = 0) {
        self.words = words
        self.tentative = tentative
        self.now = now
    }

    public var newStable: [String] { words.map(\.text) }
    public var isEmpty: Bool { words.isEmpty && tentative.isEmpty }
}
