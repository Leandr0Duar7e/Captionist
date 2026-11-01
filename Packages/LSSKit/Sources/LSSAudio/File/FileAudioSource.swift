@preconcurrency import AVFoundation
import Foundation
import LSSCore

/// Plays a file into the pipeline as if it were live audio (L3 tests, `lss-diagnose pipeline`).
public final class FileAudioSource: AudioSource, @unchecked Sendable {
    public let url: URL
    public let realTime: Bool
    public let blockSeconds: Double
    private var task: Task<Void, Never>?

    public init(url: URL, realTime: Bool = true, blockSeconds: Double = 0.02) {
        self.url = url
        self.realTime = realTime
        self.blockSeconds = blockSeconds
    }

    /// Reads any audio file as 16 kHz mono Float32.
    public static func readMono16k(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let inFmt = file.processingFormat
        guard let buf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(file.length)) else {
            return []
        }
        try file.read(into: buf)
        let ch = Int(inFmt.channelCount)
        let n = Int(buf.frameLength)
        var interleaved = [Float](repeating: 0, count: n * ch)
        for c in 0..<ch {
            let p = buf.floatChannelData![c]
            for i in 0..<n { interleaved[i * ch + c] = p[i] }
        }
        guard let r = Resampler(inputRate: inFmt.sampleRate, channels: ch) else { return [] }
        return r.process(interleaved: interleaved)
    }

    public func start() async throws -> AsyncStream<[Float]> {
        let samples = try Self.readMono16k(url)
        let (stream, cont) = AsyncStream.makeStream(of: [Float].self, bufferingPolicy: .unbounded)
        let block = Int(16_000 * blockSeconds)
        let realTime = self.realTime
        let blockSeconds = self.blockSeconds
        task = Task.detached(priority: .high) {
            let start = ContinuousClock.now
            var i = 0
            var k = 0
            while i < samples.count, !Task.isCancelled {
                cont.yield(Array(samples[i..<min(i + block, samples.count)]))
                i += block
                k += 1
                if realTime {
                    try? await Task.sleep(until: start + .seconds(Double(k) * blockSeconds), clock: .continuous)
                }
            }
            cont.finish()
        }
        return stream
    }

    public func stop() async {
        task?.cancel()
        task = nil
    }
}
