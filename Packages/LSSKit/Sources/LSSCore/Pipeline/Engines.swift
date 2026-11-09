import Foundation

/// Streaming speech recognizer fed with 16 kHz mono Float32 (ARCHITECTURE §2, LSSSpeech).
public protocol SpeechEngine: AnyObject, Sendable {
    var id: String { get }
    func load() async throws
    /// One silent inference so the first real audio runs warm (D-19).
    func warmUp() async throws
    /// Feeds audio; returns what changed, if anything.
    func feed(_ samples: [Float]) async throws -> TranscriptUpdate
    /// Commits everything pending (end of stream).
    func flush() async throws -> TranscriptUpdate
    /// Mid-stream: the speaker paused, so the word(s) still pending are final. Returns them as
    /// stable without padding or decoding, so a pause closes a block with its last word (D-32).
    func finalizePending() async -> TranscriptUpdate
    /// Drops all context, e.g. after a long silence (VAD-04).
    func reset() async
}

extension SpeechEngine {
    public func finalizePending() async -> TranscriptUpdate { TranscriptUpdate() }
}

/// Speech probability per chunk of 16 kHz audio.
public protocol VoiceActivityDetector: AnyObject, Sendable {
    func load() async throws
    /// Returns one probability per complete chunk contained in `samples` (state carried over).
    func process(_ samples: [Float]) async throws -> [Float]
    func reset() async
}

/// A source of 16 kHz mono Float32 blocks (system audio capture, or a file played in real time).
public protocol AudioSource: Sendable {
    func start() async throws -> AsyncStream<[Float]>
    func stop() async
}
