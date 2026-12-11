import AVFoundation
import Foundation

/// One narrated sentence: a real audio file on disk plus its measured duration.
public struct SentenceAudio: Sendable, Hashable {
    public var index: Int
    public var text: String
    /// What was actually spoken after symbol/LaTeX substitution.
    public var spokenText: String
    public var fileURL: URL
    public var duration: TimeInterval
    public var voiceIdentifier: String?

    public init(index: Int, text: String, spokenText: String, fileURL: URL, duration: TimeInterval, voiceIdentifier: String? = nil) {
        self.index = index; self.text = text; self.spokenText = spokenText
        self.fileURL = fileURL; self.duration = duration; self.voiceIdentifier = voiceIdentifier
    }
}

public protocol SentenceNarrating: Sendable {
    func narrate(sentences: [String], into directory: URL, prefix: String, language: String?) async throws -> [SentenceAudio]
}

public enum NarratorError: Error, Equatable, Sendable {
    case noAudio(sentence: Int)
    case timedOut(sentence: Int)
    case conversionFailed(String)
    case cancelled
}

/// Turns written text into speakable text: LaTeX commands and common symbols get spoken forms,
/// so the synthesizer never reads a backslash out loud or chokes on `^` and `_`.
public enum SpeechText {
    public static func speakable(_ raw: String) -> String {
        var text = raw
        let commands: [(String, String)] = [
            ("\\rightarrow", " arrow "), ("\\longrightarrow", " arrow "), ("\\to", " to "),
            ("\\approx", " is approximately "), ("\\times", " times "), ("\\cdot", " times "),
            ("\\div", " divided by "), ("\\frac", " fraction "), ("\\sqrt", " square root of "),
            ("\\neg", " not "), ("\\infty", " infinity "), ("\\pi", " pi "), ("\\theta", " theta "),
            ("\\alpha", " alpha "), ("\\beta", " beta "), ("\\gamma", " gamma "), ("\\delta", " delta "),
            ("\\Delta", " delta "), ("\\lambda", " lambda "), ("\\mu", " mu "), ("\\sigma", " sigma "),
            ("\\leq", " is at most "), ("\\le", " is at most "), ("\\geq", " is at least "), ("\\ge", " is at least "),
            ("\\neq", " is not equal to "), ("\\ne", " is not equal to "), ("\\mid", " given "),
            ("\\text", " "), ("\\mathrm", " "), ("\\mathbf", " "), ("\\mathit", " "),
            ("\\left", " "), ("\\right", " "), ("\\,", " "), ("\\;", " "), ("\\:", " "), ("\\ ", " "),
        ]
        for (command, replacement) in commands {
            text = text.replacingOccurrences(of: command, with: replacement)
        }
        // Any remaining \command is dropped rather than spoken.
        if let regex = try? NSRegularExpression(pattern: "\\\\[a-zA-Z]+") {
            let ns = text as NSString
            text = regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
        }
        let symbols: [(Character, String)] = [
            ("→", " arrow "), ("≈", " is approximately "), ("×", " times "), ("·", " times "),
            ("−", " minus "), ("–", " to "), ("—", " "), ("√", " square root of "),
            ("π", " pi "), ("θ", " theta "), ("Δ", " delta "), ("≤", " is at most "),
            ("≥", " is at least "), ("∞", " infinity "), ("≠", " is not equal to "),
            ("^", " to the power "), ("_", " subscript "), ("{", " "), ("}", " "),
            ("|", " given "), ("%", " percent "), ("$", " dollars "), ("€", " euros "),
            ("+", " plus "), ("=", " equals "),
        ]
        for (symbol, replacement) in symbols {
            text = text.replacingOccurrences(of: String(symbol), with: replacement)
        }
        // Collapse whitespace left behind by substitutions.
        let parts = text.split(whereSeparator: { $0.isWhitespace })
        return parts.joined(separator: " ")
    }
}

/// `AVSpeechSynthesizer.write` per sentence into uniform 44.1 kHz mono Float32 CAF files.
/// Durations are measured from the buffers actually produced. A sentence that yields no audio,
/// or no completion inside the timeout, fails the call instead of hanging.
public final class SpeechNarrator: SentenceNarrating, @unchecked Sendable {
    public static let sampleRate: Double = 44_100
    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 20) {
        self.timeout = timeout
    }

    /// Best installed voice for the language: exact locale first, then language code; premium
    /// quality beats enhanced beats default. `nil` language means the device default voice.
    public static func bestVoice(language: String?) -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices()
        guard let language, !language.isEmpty else {
            return AVSpeechSynthesisVoice(language: Locale.current.language.languageCode?.identifier ?? "en")
        }
        let wanted = language.lowercased()
        let languageCode = String(wanted.prefix(2))
        func quality(_ voice: AVSpeechSynthesisVoice) -> Int {
            switch voice.quality {
            case .premium: return 3
            case .enhanced: return 2
            default: return 1
            }
        }
        let ranked = voices.filter {
            $0.language.lowercased() == wanted || $0.language.lowercased().hasPrefix(languageCode)
        }.sorted {
            let aExact = $0.language.lowercased() == wanted
            let bExact = $1.language.lowercased() == wanted
            if aExact != bExact { return aExact }
            return quality($0) > quality($1)
        }
        return ranked.first ?? AVSpeechSynthesisVoice(language: language)
    }

    public func narrate(sentences: [String], into directory: URL, prefix: String, language: String?) async throws -> [SentenceAudio] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let synthesizer = AVSpeechSynthesizer()
        let voice = Self.bestVoice(language: language)
        var results: [SentenceAudio] = []
        for (index, sentence) in sentences.enumerated() {
            if Task.isCancelled { throw NarratorError.cancelled }
            let spoken = SpeechText.speakable(sentence)
            let buffers = try await synthesize(synthesizer: synthesizer, spoken: spoken, voice: voice, index: index)
            guard !buffers.isEmpty else { throw NarratorError.noAudio(sentence: index) }
            let fileURL = directory.appendingPathComponent("\(prefix)_\(index).caf")
            let duration = try Self.write(buffers: buffers, to: fileURL)
            guard duration > 0 else { throw NarratorError.noAudio(sentence: index) }
            results.append(SentenceAudio(index: index, text: sentence, spokenText: spoken,
                                         fileURL: fileURL, duration: duration, voiceIdentifier: voice?.identifier))
        }
        return results
    }

    private final class ResumeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if resumed { return false }
            resumed = true; return true
        }
    }

    private func synthesize(synthesizer: AVSpeechSynthesizer, spoken: String, voice: AVSpeechSynthesisVoice?, index: Int) async throws -> [AVAudioPCMBuffer] {
        let utterance = AVSpeechUtterance(string: spoken)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        let timeout = self.timeout
        let box = ResumeBox()
        return try await withCheckedThrowingContinuation { continuation in
            let collected = NSMutableArray()
            let collectLock = NSLock()
            let finishTask = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0.2, timeout) * 1_000_000_000))
                if box.claim() {
                    continuation.resume(throwing: NarratorError.timedOut(sentence: index))
                }
            }
            synthesizer.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    finishTask.cancel()
                    if box.claim() {
                        collectLock.lock()
                        let snapshot = collected.compactMap { $0 as? AVAudioPCMBuffer }
                        collectLock.unlock()
                        continuation.resume(returning: snapshot)
                    }
                    return
                }
                // Copy: the synthesizer may reuse its buffer storage.
                if let copy = Self.copy(of: pcm) {
                    collectLock.lock(); collected.add(copy); collectLock.unlock()
                }
            }
        }
    }

    private static func copy(of buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let channels = Int(buffer.format.channelCount)
        for ch in 0..<channels {
            guard let src = buffer.floatChannelData?[ch], let dst = copy.floatChannelData?[ch] else { continue }
            dst.update(from: src, count: Int(buffer.frameLength))
        }
        if buffer.format.commonFormat != .pcmFormatFloat32, let intSrc = buffer.int16ChannelData, let intDst = copy.int16ChannelData {
            for ch in 0..<channels {
                intDst[ch].update(from: intSrc[ch], count: Int(buffer.frameLength))
            }
        }
        return copy
    }

    /// Converts collected buffers to the uniform format and writes one CAF file; returns measured seconds.
    static func write(buffers: [AVAudioPCMBuffer], to fileURL: URL) throws -> TimeInterval {
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            throw NarratorError.conversionFailed("cannot create 44.1 kHz mono format")
        }
        let file = try AVAudioFile(forWriting: fileURL, settings: targetFormat.settings)
        var totalFrames: AVAudioFrameCount = 0
        guard let first = buffers.first else { return 0 }
        if first.format == targetFormat {
            for buffer in buffers {
                try file.write(from: buffer)
                totalFrames += buffer.frameLength
            }
        } else {
            guard let converter = AVAudioConverter(from: first.format, to: targetFormat) else {
                throw NarratorError.conversionFailed("no converter from \(first.format)")
            }
            var position = 0
            var converterError: NSError?
            let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
                if position >= buffers.count {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let input = buffers[position]
                position += 1
                outStatus.pointee = .haveData
                return input
            }
            while true {
                guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 16_384) else {
                    throw NarratorError.conversionFailed("output buffer allocation failed")
                }
                let status = converter.convert(to: output, error: &converterError, withInputFrom: inputBlock)
                if output.frameLength > 0 {
                    try file.write(from: output)
                    totalFrames += output.frameLength
                }
                if status == .error {
                    throw NarratorError.conversionFailed(converterError?.localizedDescription ?? "conversion failed")
                }
                if status == .endOfStream { break }
            }
        }
        return Double(totalFrames) / sampleRate
    }
}
