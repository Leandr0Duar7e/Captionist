import CoreML
import Foundation
import LSSCore

/// Small MLMultiArray helpers for the Core ML speech models.
enum MLArrays {
    static func zeros(_ shape: [Int], _ type: MLMultiArrayDataType) throws -> MLMultiArray {
        let a = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: type)
        let bytes = type == .float16 ? 2 : 4
        memset(a.dataPointer, 0, a.count * bytes)
        return a
    }

    /// A named model output, or `EngineError.missingOutput` (never a crash).
    static func output(_ p: MLFeatureProvider, _ name: String, engine: String) throws -> MLMultiArray {
        guard let a = p.featureValue(for: name)?.multiArrayValue else {
            throw EngineError.missingOutput(engine: engine, name: name)
        }
        return a
    }

    @inline(__always) static func value(_ a: MLMultiArray, _ i: Int) -> Float {
        switch a.dataType {
        case .float16: Float(a.dataPointer.assumingMemoryBound(to: Float16.self)[i])
        case .float32: a.dataPointer.assumingMemoryBound(to: Float.self)[i]
        default: a[i].floatValue
        }
    }

    static func argmax(_ a: MLMultiArray) -> Int {
        var best = 0
        var bestV = -Float.infinity
        for i in 0..<a.count {
            let v = value(a, i)
            if v > bestV {
                bestV = v
                best = i
            }
        }
        return best
    }
}

/// Reads a JSON sidecar of a model folder; a missing or malformed file is `EngineError.badConfig`.
func readJSON<T>(_ dir: URL, _ name: String, as: T.Type, engine: String) throws -> T {
    do {
        let any = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent(name)))
        guard let value = any as? T else {
            throw EngineError.badConfig(engine: engine, detail: "\(name): unexpected format")
        }
        return value
    } catch let e as EngineError {
        throw e
    } catch {
        throw EngineError.badConfig(engine: engine, detail: "\(name): \(error.localizedDescription)")
    }
}
