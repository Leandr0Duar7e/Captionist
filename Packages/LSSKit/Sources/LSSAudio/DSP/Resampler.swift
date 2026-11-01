@preconcurrency import AVFoundation
import Accelerate

/// Downmixes interleaved frames to mono and resamples to 16 kHz (RT-03).
public final class Resampler {
    public let inputRate: Double
    public let channels: Int
    public static let outputRate: Double = 16_000
    private let converter: AVAudioConverter
    private let inFormat: AVAudioFormat
    private let outFormat: AVAudioFormat

    public init?(inputRate: Double, channels: Int) {
        guard
            let inF = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false),
            let outF = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: Self.outputRate, channels: 1, interleaved: false),
            let conv = AVAudioConverter(from: inF, to: outF)
        else { return nil }
        conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        conv.primeMethod = .none
        self.inputRate = inputRate
        self.channels = max(channels, 1)
        converter = conv
        inFormat = inF
        outFormat = outF
    }

    /// Averages interleaved channels into one.
    public static func downmix(_ interleaved: [Float], channels: Int) -> [Float] {
        guard channels > 1 else { return interleaved }
        let frames = interleaved.count / channels
        var mono = [Float](repeating: 0, count: frames)
        interleaved.withUnsafeBufferPointer { src in
            for c in 0..<channels {
                vDSP_vadd(src.baseAddress! + c, vDSP_Stride(channels), mono, 1, &mono, 1, vDSP_Length(frames))
            }
        }
        var scale = 1 / Float(channels)
        vDSP_vsmul(mono, 1, &scale, &mono, 1, vDSP_Length(frames))
        return mono
    }

    /// Interleaved input at `inputRate` → 16 kHz mono.
    public func process(interleaved: [Float]) -> [Float] {
        let mono = Self.downmix(interleaved, channels: channels)
        if inputRate == Self.outputRate { return mono }
        guard !mono.isEmpty,
            let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(mono.count))
        else { return [] }
        inBuf.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { inBuf.floatChannelData![0].update(from: $0.baseAddress!, count: mono.count) }
        let cap = AVAudioFrameCount(Double(mono.count) * Self.outputRate / inputRate) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return [] }
        var fed = false
        var error: NSError?
        converter.convert(to: outBuf, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return inBuf
        }
        let n = Int(outBuf.frameLength)
        return Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: n))
    }

    public static func rms(_ x: [Float]) -> Float {
        guard !x.isEmpty else { return 0 }
        var r: Float = 0
        vDSP_rmsqv(x, 1, &r, vDSP_Length(x.count))
        return r
    }
}
