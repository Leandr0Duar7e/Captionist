import CoreML
import Foundation
import LSSCore

/// Official Silero VAD v6.2.3, converted by us to Core ML (D-24; `scripts/convert-silero.sh`).
/// Each call takes 64 context samples + 512 new samples at 16 kHz and returns one probability.
public final class SileroVAD: VoiceActivityDetector, @unchecked Sendable {
    // @unchecked: driven only by the pipeline's pump task, one call at a time (stop() awaits it).
    public let id = "silero-vad"
    private let modelURL: URL
    private var model: MLModel?
    private var input: MLMultiArray?
    private var state: MLMultiArray?
    private var context = [Float](repeating: 0, count: 64)
    private var pending: [Float] = []

    public init(modelURL: URL) {
        self.modelURL = modelURL
    }

    public func load() async throws {
        do {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .cpuOnly
            model = try MLModel(contentsOf: modelURL, configuration: cfg)
            input = try MLMultiArray(shape: [1, 576], dataType: .float32)
        } catch {
            throw EngineError.modelLoad(engine: id, detail: error.localizedDescription)
        }
        try resetState()
    }

    public func process(_ samples: [Float]) async throws -> [Float] {
        guard let model, let input, var state else { throw EngineError.notLoaded(engine: id) }
        pending.append(contentsOf: samples)
        var probs: [Float] = []
        var offset = 0
        let p = input.dataPointer.assumingMemoryBound(to: Float.self)
        while pending.count - offset >= 512 {
            context.withUnsafeBufferPointer { c in
                if let b = c.baseAddress { p.update(from: b, count: 64) }
            }
            pending.withUnsafeBufferPointer { s in
                if let b = s.baseAddress { (p + 64).update(from: b + offset, count: 512) }
            }
            let out = try await model.prediction(
                from: MLDictionaryFeatureProvider(dictionary: ["audio": input, "state_in": state]))
            state = try MLArrays.output(out, "state_out", engine: id)
            probs.append(MLArrays.value(try MLArrays.output(out, "prob", engine: id), 0))
            context = Array(pending[(offset + 448)..<(offset + 512)])
            offset += 512
        }
        self.state = state
        pending.removeFirst(offset)
        return probs
    }

    public func reset() async { try? resetState() }

    private func resetState() throws {
        state = try MLArrays.zeros([2, 1, 128], .float32)
        context = [Float](repeating: 0, count: 64)
        pending = []
    }
}
