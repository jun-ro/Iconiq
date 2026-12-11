import AVFoundation
import Foundation
import IconiqCore

/// Re-transcribes a saved safety audio file through a `SpeechEngine` as
/// fast as the engine allows (no realtime pacing), starting at a given
/// time, returning words with absolute (file-timeline) times.
///
/// Input may be one audio file (CAF/AAC/…) or a directory of rolling
/// safety segments (`segment-000000.m4a`, … as written by
/// `MicrophoneCapture`), which are fed in name order. This is the recovery
/// path after an engine failure or a crash: capture keeps a safety file
/// precisely so this exists.
public actor FileTranscriber {
    private let engine: any SpeechEngine
    private let converter = Mono16kConverter()

    public init(engine: any SpeechEngine) {
        self.engine = engine
    }

    /// Transcribes from `startTime` (seconds into the file/segment
    /// timeline) to the end. Progress is 0...1 of the audio from
    /// `startTime` to the end. Word times in the result are absolute file
    /// times (`startTime` is added back). Honours cancellation: a
    /// cancelled run finishes the engine and throws `CancellationError`.
    public func transcribe(
        fileURL: URL,
        startTime: TimeInterval = 0,
        locale: Locale = .current,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> [TranscriptWord] {
        do {
            return try await transcribeOrThrow(fileURL: fileURL, startTime: startTime, locale: locale, progress: progress)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as SpeechError {
            throw error
        } catch {
            throw SpeechErrorMapping.map(error)
        }
    }

    private func transcribeOrThrow(
        fileURL: URL,
        startTime: TimeInterval,
        locale: Locale,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [TranscriptWord] {
        let sources = try Self.sources(at: fileURL)
        guard !sources.isEmpty else { throw SpeechError.modelMissing }

        // Total duration, for progress.
        var totalDuration: TimeInterval = 0
        for source in sources {
            let file = try AVAudioFile(forReading: source)
            totalDuration += Self.duration(of: file)
        }
        let fromTime = max(0, startTime)
        let totalFromStart = max(0, totalDuration - fromTime)
        guard totalFromStart > 0 else { return [] }

        try await engine.prepare()
        let stream = try await engine.start(locale: locale)
        let collector = Task { () -> [TranscriptWord] in
            var words: [TranscriptWord] = []
            do {
                for try await event in stream {
                    if case .words(let batch) = event {
                        words.append(contentsOf: batch)
                    }
                }
            } catch {
                // Engine errors surface through feed/finish; ignore here.
            }
            return words
        }

        var fedSamples: Int64 = 0
        var nextStartSample: Int64 = 0
        do {
            var skippedSeconds: TimeInterval = 0
            for source in sources {
                try Task.checkCancellation()
                let file = try AVAudioFile(forReading: source)
                let duration = Self.duration(of: file)
                let remainingSkip = fromTime - skippedSeconds
                if remainingSkip >= duration {
                    skippedSeconds += duration
                    continue
                }
                if remainingSkip > 0 {
                    let skipFrames = AVAudioFramePosition(remainingSkip * file.processingFormat.sampleRate)
                    file.framePosition = min(skipFrames, file.length)
                }
                while file.framePosition < file.length {
                    try Task.checkCancellation()
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else { break }
                    try file.read(into: buffer)
                    if buffer.frameLength == 0 { break }
                    let samples = converter.convert(buffer)
                    guard !samples.isEmpty else { continue }
                    let chunk = AudioChunk(samples: samples, startSample: nextStartSample)
                    nextStartSample += Int64(samples.count)
                    try await engine.feed(chunk)
                    fedSamples = nextStartSample
                    let elapsed = Double(fedSamples) / Double(AudioChunk.sampleRate)
                    progress(min(1, elapsed / totalFromStart))
                }
                skippedSeconds += duration
            }
            try Task.checkCancellation()
            try await engine.finish()
        } catch {
            // Stop the engine either way; a cancelled/failed run must not
            // leave the engine half-fed.
            try? await engine.finish()
            collector.cancel()
            if error is CancellationError { throw CancellationError() }
            throw error
        }

        let rawWords = await collector.value
        progress(1)
        return rawWords.map { word in
            TranscriptWord(
                text: word.text,
                start: word.start + fromTime,
                end: word.end + fromTime,
                speaker: word.speaker)
        }
    }

    /// One file, or the ordered segments of a safety directory.
    static func sources(at url: URL) throws -> [URL] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw SpeechError.modelMissing
        }
        if isDirectory.boolValue {
            let segments = SafetyAudioWriter.segmentURLs(in: url)
            if !segments.isEmpty { return segments }
            // Fall back to every readable audio file in the directory.
            let items = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
            return items.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        return [url]
    }

    static func duration(of file: AVAudioFile) -> TimeInterval {
        let rate = file.processingFormat.sampleRate
        guard rate > 0 else { return 0 }
        return Double(file.length) / rate
    }
}
