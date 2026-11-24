import Foundation

/// What a speech model must provide: decode one window of 16 kHz audio into words with absolute
/// times (`start` = the window's start on the engine clock). Everything else is shared.
public protocol WindowDecoder: AnyObject, Sendable {
    var id: String { get }
    /// Loads the model; called once, before any decode.
    func load() async throws
    func decode(_ samples: [Float], start: Double) throws -> [TimedWord]
}

/// The one speech engine shell for every language (user review 11-22: no per-language copies):
/// the window loop (`WindowedStream`: buffer, schedule, clock, commit, reset), warm-up and decode
/// timing are here once; a `WindowDecoder` supplies only the model. An actor, so one engine never
/// runs two decodes at once, even across pipeline restarts (engines are reused).
public actor WindowedSpeechEngine: SpeechEngine {
    public nonisolated let id: String
    private let decoder: any WindowDecoder
    private var stream: WindowedStream
    private var loaded = false
    /// Recent decode times (ms), bounded; diagnostics.
    public private(set) var decodeMs: [Double] = []

    public init(decoder: any WindowDecoder, config: WindowedStream.Config) {
        id = decoder.id
        self.decoder = decoder
        stream = WindowedStream(config)
    }

    public func load() async throws {
        guard !loaded else { return }
        try await decoder.load()
        loaded = true
    }

    public func warmUp() async throws {
        let samples = [Float](repeating: 0, count: Int(stream.config.window * Double(stream.config.sampleRate)))
        _ = try timedDecode(samples, start: 0)
        stream.reset()
        decodeMs = []
    }

    public func feed(_ samples: [Float]) async throws -> TranscriptUpdate {
        guard let window = stream.append(samples) else { return TranscriptUpdate(now: stream.now) }
        return try commit(window)
    }

    public func flush() async throws -> TranscriptUpdate {
        guard let window = stream.finalWindow() else { return TranscriptUpdate(now: stream.now) }
        return try commit(window)
    }

    public func reset() async { stream.reset() }

    private func commit(_ window: WindowedStream.Window) throws -> TranscriptUpdate {
        let (words, seconds) = try timedDecode(window.samples, start: window.start)
        return stream.commit(words, of: window, decodeSeconds: seconds)
    }

    private func timedDecode(_ samples: [Float], start: Double) throws -> ([TimedWord], Double) {
        guard loaded else { throw EngineError.notLoaded(engine: id) }
        let t0 = ContinuousClock.now
        let words = try decoder.decode(samples, start: start)
        let d = ContinuousClock.now - t0
        let seconds = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        decodeMs.append(seconds * 1000)
        if decodeMs.count > 2000 { decodeMs.removeFirst(1000) }
        return (words, seconds)
    }
}
