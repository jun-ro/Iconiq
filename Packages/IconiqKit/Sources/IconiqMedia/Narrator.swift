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
    private static let commands: [String: String] = [
        "rightarrow": "leads to", "longrightarrow": "leads to", "to": "to",
        "approx": "is approximately", "times": "times", "cdot": "times", "div": "divided by",
        "pm": "plus or minus", "sqrt": "square root of", "neg": "not", "infty": "infinity",
        "pi": "pi", "theta": "theta", "alpha": "alpha", "beta": "beta", "gamma": "gamma",
        "delta": "delta", "Delta": "delta", "lambda": "lambda", "mu": "mu", "sigma": "sigma",
        "omega": "omega", "sum": "the sum of", "int": "the integral of",
        "leq": "is at most", "le": "is at most", "geq": "is at least", "ge": "is at least",
        "neq": "is not equal to", "ne": "is not equal to", "mid": "given",
        "sin": "sine", "cos": "cosine", "tan": "tangent", "ln": "natural log", "log": "log",
    ]

    private static let symbols: [(String, String)] = [
        ("→", "leads to"), ("≈", "is approximately"), ("×", "times"), ("·", "times"), ("÷", "divided by"),
        ("±", "plus or minus"), ("−", "minus"), ("√", "square root of"), ("π", "pi"), ("θ", "theta"),
        ("Δ", "delta"), ("≤", "is at most"), ("≥", "is at least"), ("∞", "infinity"),
        ("≠", "is not equal to"), ("²", "squared"), ("³", "cubed"), ("^", "to the power of"), ("_", " "),
        ("{", " "), ("}", " "), ("\\", " "), ("|", "given"), ("%", "percent"), ("€", "euros"),
        ("+", "plus"), ("=", "equals"),
    ]

    public static func speakable(_ raw: String) -> String {
        var text = raw
        func replace(_ pattern: String, _ template: String) {
            text = text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        // "$x^2$" marks maths, "$5" is money.
        replace(#"\$(?!\s)([^$]*[^\s$])\$(?!\d)"#, "$1")
        replace(#"\$\s?(\d[\d,]*(?:\.\d+)?)"#, "$1 dollars")
        text = text.replacingOccurrences(of: "$", with: " ")
        replace(#"\\[dt]?frac\s*\{([^{}]*)\}\s*\{([^{}]*)\}"#, " $1 over $2 ")
        replace(#"\^\{?2\}?(?!\.?\d)"#, " squared ")
        replace(#"\^\{?3\}?(?!\.?\d)"#, " cubed ")
        replace(#"(?<=\d)\s?–\s?(?=\d)"#, " to ")
        replace(#"\s*[–—]\s*"#, ", ")
        // Whole command names only, so \left is never read as \le. Unknown ones are layout: drop them.
        if let regex = try? NSRegularExpression(pattern: #"\\([a-zA-Z]+)"#) {
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                guard let whole = Range(match.range, in: text), let name = Range(match.range(at: 1), in: text) else { continue }
                text.replaceSubrange(whole, with: " " + (commands[String(text[name])] ?? "") + " ")
            }
        }
        for (symbol, words) in symbols {
            text = text.replacingOccurrences(of: symbol, with: " " + words + " ")
        }
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.replacingOccurrences(of: #" ([,.;:?!])"#, with: "$1", options: .regularExpression)
    }
}

/// `AVSpeechSynthesizer.write` per sentence into uniform 44.1 kHz mono Float32 CAF files.
/// Durations are measured from the buffers actually produced. A sentence that yields no audio,
/// or no completion inside the timeout, fails the call instead of hanging.
public final class SpeechNarrator: SentenceNarrating, @unchecked Sendable {
    public static let sampleRate: Double = 44_100
    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 60) {
        self.timeout = timeout
    }

    /// Best installed voice. With a language, the exact region comes first. Without one, lectures
    /// are English, so the best English voice wins. Premium beats enhanced beats standard, and
    /// joke voices are never used.
    public static func bestVoice(language: String?) -> AVSpeechSynthesisVoice? {
        let requested = language.flatMap { $0.isEmpty ? nil : $0 }
        let wanted = (requested ?? "en-US").lowercased()
        let languageCode = String(wanted.prefix { $0 != "-" && $0 != "_" })
        let standard = AVSpeechSynthesisVoice(language: requested ?? "en-US")

        func score(_ voice: AVSpeechSynthesisVoice) -> Int {
            let quality: Int
            switch voice.quality {
            case .premium: quality = 2
            case .enhanced: quality = 1
            default: quality = 0
            }
            let exact = voice.language.lowercased() == wanted ? 1 : 0
            let usual = voice.identifier == standard?.identifier ? 1 : 0
            return (requested == nil ? quality * 4 + exact * 2 : exact * 8 + quality * 2) + usual
        }
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter {
            let code = $0.language.lowercased()
            return (code == languageCode || code.hasPrefix(languageCode + "-")) && !$0.voiceTraits.contains(.isNoveltyVoice)
        }
        return candidates.max { score($0) < score($1) } ?? standard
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
        // It must outlive the last sentence: nothing else keeps it while it works.
        withExtendedLifetime(synthesizer) {}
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
