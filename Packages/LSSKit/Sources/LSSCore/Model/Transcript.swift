import Foundation

/// A word from a speech engine with its audio time in seconds since capture start.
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

/// One update from a speech engine.
///
/// `stable` words never change once emitted (Nemotron output, Whisper words committed by
/// LocalAgreement). `tentative` is the current guess after them and replaces the previous one.
public struct TranscriptUpdate: Equatable, Sendable {
    public var newStable: [String]
    public var tentative: [String]
    /// The engine or the VAD saw the end of an utterance; any open clause closes.
    public var endOfUtterance: Bool

    public init(newStable: [String] = [], tentative: [String] = [], endOfUtterance: Bool = false) {
        self.newStable = newStable
        self.tentative = tentative
        self.endOfUtterance = endOfUtterance
    }

    public var isEmpty: Bool { newStable.isEmpty && tentative.isEmpty && !endOfUtterance }
}
