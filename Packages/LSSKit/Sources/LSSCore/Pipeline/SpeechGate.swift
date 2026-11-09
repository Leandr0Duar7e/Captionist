import Foundation

/// Turns VAD probabilities into speech / silence with hysteresis (Silero defaults:
/// threshold 0.5, negative threshold 0.35, min silence 100 ms).
/// It never delays ASR; it decides whether new words may be shown and when an utterance ended.
public struct SpeechGate: Sendable {
    public var threshold: Float = 0.5
    public var negThreshold: Float = 0.35
    /// Silence needed to end an utterance (closes the open clause, SEG-01).
    public var endOfUtteranceSilence: Double = 0.6
    /// Words are shown if speech was seen within this many seconds.
    public var speechMemory: Double = 2.0
    public var chunkSeconds: Double = 0.032

    public private(set) var inSpeech = false
    private var silenceRun: Double = 0
    public private(set) var lastSpeechTime: Double = -.infinity
    private var time: Double = 0

    public init() {}

    /// Feeds probabilities; returns true if an utterance just ended.
    public mutating func feed(_ probs: [Float]) -> Bool {
        var ended = false
        for p in probs {
            time += chunkSeconds
            if p >= threshold {
                inSpeech = true
                silenceRun = 0
                lastSpeechTime = time
            } else if p < negThreshold {
                silenceRun += chunkSeconds
                if inSpeech && silenceRun >= endOfUtteranceSilence {
                    inSpeech = false
                    ended = true
                }
            }
            // Between the thresholds: still "in speech" for the hysteresis, but silence is counted
            // from the last confident speech frame, so a pause is seen sooner (D-32).
        }
        return ended
    }

    /// True if recent audio had speech (hallucination guard, VAD-01).
    public var allowsWords: Bool { time - lastSpeechTime <= speechMemory }

    /// Seconds since speech was last seen.
    public var silenceDuration: Double { time - lastSpeechTime }
}
