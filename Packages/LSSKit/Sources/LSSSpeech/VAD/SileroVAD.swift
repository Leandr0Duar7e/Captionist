import CoreML
import Foundation
import LSSCore

/// Official Silero VAD v6.2.3, converted by us to Core ML (D-24; `scripts/convert-silero.sh`).
/// Each call takes 64 context samples + 512 new samples at 16 kHz and returns one probability.
public final class SileroVAD: VoiceActivityDetector, @unchecked Sendable {
    private let modelURL: URL
    private var model: MLModel!
    private var state: MLMultiArray!
    private var context = [Float](repeating: 0, count: 64)
    private var pending: [Float] = []
    private var input: MLMultiArray!

    public init(modelURL: URL) {
        self.modelURL = modelURL
    }

    public func load() async throws {
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: modelURL, configuration: cfg)
        input = try MLMultiArray(shape: [1, 576], dataType: .float32)
        resetSync()
    }

    public func process(_ samples: [Float]) async throws -> [Float] {
        try processSync(samples)
    }

    private func processSync(_ samples: [Float]) throws -> [Float] {
        pending.append(contentsOf: samples)
        var probs: [Float] = []
        var offset = 0
        let p = input.dataPointer.assumingMemoryBound(to: Float.self)
        while pending.count - offset >= 512 {
            context.withUnsafeBufferPointer { p.update(from: $0.baseAddress!, count: 64) }
            pending.withUnsafeBufferPointer { (p + 64).update(from: $0.baseAddress! + offset, count: 512) }
            let out = try model.prediction(
                from: MLDictionaryFeatureProvider(dictionary: ["audio": input!, "state_in": state!]))
            state = out.featureValue(for: "state_out")!.multiArrayValue!
            let prob = out.featureValue(for: "prob")!.multiArrayValue!
            probs.append(
                prob.dataType == .float32 ? prob.dataPointer.assumingMemoryBound(to: Float.self)[0] : prob[0].floatValue
            )
            context = Array(pending[(offset + 448)..<(offset + 512)])
            offset += 512
        }
        pending.removeFirst(offset)
        return probs
    }

    public func reset() async { resetSync() }

    private func resetSync() {
        state = try? MLMultiArray(shape: [2, 1, 128], dataType: .float32)
        if let state { memset(state.dataPointer, 0, state.count * 4) }
        context = [Float](repeating: 0, count: 64)
        pending = []
    }
}
