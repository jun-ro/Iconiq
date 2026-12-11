import AVFoundation
import Foundation
import IconiqCore

/// Pure helpers that are unit-tested without a microphone or a model.
public enum AudioMath {
    /// RMS level in 0...1. A full-scale sine reads about 0.7 before clamping;
    /// the value is intentionally a plain RMS, not a perceptual meter.
    public static func level(for samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for sample in samples {
            let value = Double(sample)
            sum += value * value
        }
        let rms = (sum / Double(samples.count)).squareRoot()
        return Float(min(1, max(0, rms)))
    }

    /// Level for meters. Speech across a room has an RMS near 0.01, which would
    /// barely move a linear meter, so -55...-15 dB is spread over 0...1.
    public static func displayLevel(for samples: [Float]) -> Float {
        let rms = level(for: samples)
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(1, max(0, (decibels + 55) / 40))
    }

    public static func isQuiet(_ samples: [Float], threshold: Float = 0.005) -> Bool {
        level(for: samples) < threshold
    }
}

/// Counts samples from the start of a session, excluding pauses. The capture
/// layer only asks it to count samples that were actually recorded, so a
/// paused interval never advances the clock.
public struct SampleClock: Equatable, Sendable {
    public private(set) var nextSample: Int64 = 0

    public init() {}

    /// Returns the absolute start sample for a chunk of `count` recorded samples.
    public mutating func takeStart(count: Int) -> Int64 {
        let start = nextSample
        nextSample += Int64(max(0, count))
        return start
    }

    public var elapsedSeconds: TimeInterval {
        Double(nextSample) / Double(AudioChunk.sampleRate)
    }
}

/// Stateful converter to 16 kHz mono Float32 using `AVAudioConverter`.
/// One converter must be used for a whole stream so resampling phase is
/// continuous across buffers; create a new one when the input format changes.
public final class Mono16kConverter: @unchecked Sendable {
    public static var outputFormat: AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
    }

    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private let queue = DispatchQueue(label: "iconiq.speech.mono16k")

    public init() {}

    /// Converts one buffer. Returns an empty array for an empty buffer.
    /// Must not be called concurrently from several queues without ordering;
    /// the capture layer calls it from one serial queue.
    public func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard buffer.frameLength > 0 else { return [] }
        let output = queue.sync { convertLocked(buffer) }
        return output
    }

    private func convertLocked(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard let outputFormat = Self.outputFormat else { return [] }
        if converter == nil || converterInputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: outputFormat)
            converterInputFormat = buffer.format
        }
        guard let converter else { return [] }

        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: max(1, capacity)) else { return [] }

        var consumed = false
        let status = converter.convert(to: outBuffer, error: nil) { _, outStatus in
            if consumed {
                // Not `.endOfStream`: that ends the converter, and every later
                // buffer of the recording would come out empty.
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, let channel = outBuffer.floatChannelData else { return [] }
        let count = Int(outBuffer.frameLength)
        guard count > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: channel[0], count: count))
    }

    public func reset() {
        queue.sync {
            converter?.reset()
        }
    }
}

/// Convenience for engines: 16 kHz mono Float32 samples -> `AVAudioPCMBuffer`.
public enum PCMBufferFactory {
    public static func makeBuffer(samples: [Float]) -> AVAudioPCMBuffer? {
        guard let format = Mono16kConverter.outputFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, samples.count)))
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channel = buffer.floatChannelData else { return nil }
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                channel[0].update(from: base, count: samples.count)
            }
        }
        return buffer
    }

    /// Converts samples to an arbitrary target format (used for Apple's
    /// analyzer format). Returns nil when conversion is impossible.
    public static func convert(samples: [Float], to targetFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let source = makeBuffer(samples: samples) else { return nil }
        if source.format == targetFormat { return source }
        guard let converter = AVAudioConverter(from: source.format, to: targetFormat) else { return nil }
        let ratio = targetFormat.sampleRate / source.format.sampleRate
        let capacity = AVAudioFrameCount(Double(samples.count) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(1, capacity)) else { return nil }
        var consumed = false
        let status = converter.convert(to: out, error: nil) { _, outStatus in
            if consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return source
        }
        guard status != .error else { return nil }
        return out
    }
}
