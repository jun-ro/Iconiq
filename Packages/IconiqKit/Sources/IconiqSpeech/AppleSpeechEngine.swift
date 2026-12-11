import AVFoundation
import Foundation
import IconiqCore
#if canImport(Speech)
import Speech
#endif

/// Splits phrase-level timed runs into words, distributing each run's time
/// span across its words in proportion to word length. Pure and tested.
public enum TimedRunSplitter {
    public static func words(fromRuns runs: [(text: String, start: TimeInterval, end: TimeInterval)]) -> [TranscriptWord] {
        var words: [TranscriptWord] = []
        for run in runs {
            let parts = run.text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard !parts.isEmpty else { continue }
            let span = max(0, run.end - run.start)
            let totalLength = parts.reduce(0) { $0 + $1.count + 1 }
            var cursor = run.start
            for (index, part) in parts.enumerated() {
                let share = span * Double(part.count + 1) / Double(max(1, totalLength))
                let end = index == parts.count - 1 ? run.end : cursor + share
                words.append(TranscriptWord(text: part, start: cursor, end: max(end, cursor)))
                cursor = end
            }
        }
        return words
    }
}

/// Pure bookkeeping for Apple results: volatile phrases replace the pending
/// tail, final phrases emit words exactly once and retire pending phrases
/// up to the finalization time.
public struct AppleResultAccumulator: Sendable {
    private struct Pending: Equatable, Sendable {
        var start: TimeInterval
        var end: TimeInterval
        var text: String
    }

    private var pending: [Pending] = []
    private var emittedKeys: Set<String> = []

    public init() {}

    public var partialText: String {
        pending.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Registers (or replaces) a volatile phrase and returns combined partial.
    public mutating func volatile(text: String, start: TimeInterval, end: TimeInterval) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return partialText }
        if let index = pending.firstIndex(where: { abs($0.start - start) < 0.001 }) {
            pending[index] = Pending(start: start, end: end, text: trimmed)
        } else {
            pending.append(Pending(start: start, end: end, text: trimmed))
            pending.sort { $0.start < $1.start }
        }
        return partialText
    }

    /// Accepts final words, dropping pending phrases covered by the
    /// finalization time and any word already emitted. Returns the new
    /// words plus the remaining partial text.
    public mutating func final(
        words: [TranscriptWord],
        finalizationTime: TimeInterval
    ) -> (newWords: [TranscriptWord], partialText: String) {
        pending.removeAll { $0.start < finalizationTime - 0.001 }
        var fresh: [TranscriptWord] = []
        for word in words {
            let key = "\(Int((word.start * 1000).rounded()))|\(word.text)"
            if emittedKeys.insert(key).inserted {
                fresh.append(word)
            }
        }
        return (fresh, partialText)
    }
}

/// Apple `SpeechAnalyzer` / `SpeechTranscriber` behind `SpeechEngine`.
/// Volatile results become `.partial` (cumulative unsettled tail); final
/// results become `.words` with absolute times and are never sent twice.
///
/// Assets must already be installed by `AppleSpeechInstaller`; this engine
/// never downloads them itself and throws `.modelMissing` otherwise.
///
/// Real recognition is **not** verified on a device — only the pure
/// accumulator and run splitting are unit-tested.
#if canImport(Speech)
@available(iOS 26, *)
public actor AppleSpeechEngine: SpeechEngine {
    public let id: SpeechEngineID = .apple

    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var outputContinuation: AsyncThrowingStream<SpeechEvent, Error>.Continuation?
    private var inputConverter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var resultsTask: Task<Void, Never>?
    private var resultsError: Error?
    private var accumulator = AppleResultAccumulator()
    private var started = false
    private var finished = false

    public init() {}

    public func prepare() async throws {
        guard SpeechTranscriber.isAvailable else {
            throw SpeechError.engineUnavailable
        }
    }

    public func start(locale: Locale) async throws -> AsyncThrowingStream<SpeechEvent, Error> {
        guard SpeechTranscriber.isAvailable else { throw SpeechError.engineUnavailable }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechError.languageUnsupported
        }
        guard !started else { throw SpeechError.engineUnavailable }

        let transcriber = SpeechTranscriber(locale: supported, preset: .timeIndexedProgressiveTranscription)
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            throw SpeechError.modelMissing
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw SpeechError.engineUnavailable
        }

        accumulator = AppleResultAccumulator()
        resultsError = nil
        finished = false

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        self.targetFormat = format
        if let sourceFormat = Mono16kConverter.outputFormat {
            self.inputConverter = AVAudioConverter(from: sourceFormat, to: format)
        }

        // Unbounded on purpose: settled words must never be dropped by a
        // buffering policy. Feed pacing (one chunk per feed call) bounds
        // growth while the consumer is keeping up.
        let stream = AsyncThrowingStream<SpeechEvent, Error>(bufferingPolicy: .unbounded) { continuation in
            self.outputContinuation = continuation
        }

        let (inputSequence, inputContinuation) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
        self.inputContinuation = inputContinuation

        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    await self?.handle(result)
                }
            } catch {
                await self?.noteResultsError(error)
            }
        }

        do {
            try await analyzer.prepareToAnalyze(in: format)
            try await analyzer.start(inputSequence: inputSequence)
        } catch {
            resultsTask?.cancel()
            throw SpeechErrorMapping.map(error)
        }
        started = true
        return stream
    }

    public func feed(_ chunk: AudioChunk) async throws {
        guard started, !finished, let inputContinuation, let targetFormat else {
            throw SpeechError.engineUnavailable
        }
        if let error = resultsError {
            throw SpeechErrorMapping.map(error)
        }
        guard let converted = convert(chunk.samples, to: targetFormat) else {
            throw SpeechError.modelFailed("Could not convert audio for SpeechAnalyzer")
        }
        let startTime = CMTime(seconds: chunk.startTime, preferredTimescale: 1_000_000)
        let input = AnalyzerInput(buffer: converted, bufferStartTime: startTime)
        _ = inputContinuation.yield(input)
    }

    public func finish() async throws {
        guard started, !finished else { return }
        finished = true
        inputContinuation?.finish()
        inputContinuation = nil

        var thrown: Error?
        if let analyzer {
            do {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch {
                thrown = error
            }
        }
        await resultsTask?.value
        resultsTask = nil
        if thrown == nil, let resultsError {
            thrown = resultsError
        }
        started = false
        analyzer = nil
        if let thrown {
            outputContinuation?.finish(throwing: SpeechErrorMapping.map(thrown))
            outputContinuation = nil
            throw SpeechErrorMapping.map(thrown)
        }
        _ = outputContinuation?.yield(.partial(""))
        outputContinuation?.finish()
        outputContinuation = nil
    }

    // MARK: - Results

    private func noteResultsError(_ error: Error) {
        resultsError = error
        if !finished {
            finished = true
            outputContinuation?.finish(throwing: SpeechErrorMapping.map(error))
            outputContinuation = nil
        }
    }

    private func handle(_ result: SpeechTranscriber.Result) {
        if result.isFinal {
            let runs = timedRuns(from: result)
            let words = TimedRunSplitter.words(fromRuns: runs)
            let outcome = accumulator.final(
                words: words,
                finalizationTime: result.resultsFinalizationTime.seconds)
            if !outcome.newWords.isEmpty {
                _ = outputContinuation?.yield(.words(outcome.newWords))
            }
            _ = outputContinuation?.yield(.partial(outcome.partialText))
        } else {
            let text = plainText(result.text)
            let partial = accumulator.volatile(
                text: text,
                start: result.range.start.seconds,
                end: result.range.end.seconds)
            _ = outputContinuation?.yield(.partial(partial))
        }
    }

    private func plainText(_ text: AttributedString) -> String {
        String(text.characters)
    }

    private func timedRuns(from result: SpeechTranscriber.Result) -> [(text: String, start: TimeInterval, end: TimeInterval)] {
        var runs: [(text: String, start: TimeInterval, end: TimeInterval)] = []
        for run in result.text.runs {
            let text = String(result.text[run.range].characters)
            if let range = run[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self] {
                runs.append((text: text, start: range.start.seconds, end: range.end.seconds))
            }
        }
        if runs.isEmpty {
            runs.append((text: plainText(result.text), start: result.range.start.seconds, end: result.range.end.seconds))
        }
        return runs
    }

    // MARK: - Conversion

    private func convert(_ samples: [Float], to targetFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let source = PCMBufferFactory.makeBuffer(samples: samples) else { return nil }
        if source.format == targetFormat { return source }
        guard let converter = inputConverter else {
            return PCMBufferFactory.convert(samples: samples, to: targetFormat)
        }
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
#endif
