import CoreML
import FluidAudio
import Foundation
import IconiqCore

/// FluidAudio adapter for the pure rollover controller. Wraps
/// `StreamingNemotronAsrManager` (560 ms tier, CPU+Neural Engine only).
actor FluidNemotronBackend: NemotronSegmentBackend {
    private let manager: StreamingNemotronAsrManager

    init(modelsDirectory: URL) async throws {
        // `.cpuAndNeuralEngine` first (time-limited), then `.cpuOnly`.
        // Loading by directory avoids FluidAudio's downloader (which
        // cannot honour allowCellular) and works offline.
        let loaded = try await NemotronLoader.loadManager(directory: modelsDirectory)
        self.manager = loaded.manager
    }

    func process(samples: [Float]) async throws {
        guard let buffer = PCMBufferFactory.makeBuffer(samples: samples) else {
            throw SpeechError.modelFailed("Could not build audio buffer")
        }
        _ = try await manager.process(audioBuffer: buffer)
    }

    func liveWords() async throws -> [SegmentWord] {
        let timings = await manager.getTokenTimings()
        return buildWordTimings(from: timings).map { SegmentWord(text: $0.word, start: $0.startTime, end: $0.endTime) }
    }

    func finishSegment() async throws -> [SegmentWord] {
        let result = try await manager.finishWithTokenTimings()
        return buildWordTimings(from: result.timings).map { SegmentWord(text: $0.word, start: $0.startTime, end: $0.endTime) }
    }

    func resetSegment() async {
        await manager.reset()
    }

    func release() async {
        await manager.cleanup()
    }
}

/// Nemotron Streaming EN 0.6B (560 ms) behind `SpeechEngine`.
///
/// Live words come from `getTokenTimings()` grouped by FluidAudio's public
/// `buildWordTimings(from:)`. Words settle once they are unchanged outside
/// the volatile tail (see `NemotronRolloverController`). At a pause after
/// 3 minutes, 5 minutes at the latest, the segment is finished with
/// timings, the rest is emitted, the backend is reset and the offset
/// advances — no word is lost or repeated across a rollover.
///
/// Real recognition and the rollover timing on a live stream are **not**
/// verified on a device; the rollover logic itself is unit-tested with a
/// fake backend.
public actor NemotronSpeechEngine: SpeechEngine {
    public let id: SpeechEngineID = .nemotron

    private let modelsBaseDirectory: URL
    private let makeBackend: @Sendable () async throws -> any NemotronSegmentBackend
    private let config: RolloverConfig
    private let requiresInstalledFiles: Bool

    private var backend: (any NemotronSegmentBackend)?
    private var controller = NemotronRolloverController()
    private var continuation: AsyncThrowingStream<SpeechEvent, Error>.Continuation?
    private var started = false
    private var finished = false
    private var prepared = false
    private var quietSeconds: TimeInterval = 0

    public init(modelsBaseDirectory: URL = ModelsDirectory.default, config: RolloverConfig = RolloverConfig()) {
        self.modelsBaseDirectory = modelsBaseDirectory
        self.config = config
        self.controller = NemotronRolloverController(config: config)
        self.makeBackend = {
            let directory = NemotronInstaller.rootDirectory(modelsBase: modelsBaseDirectory)
            return try await FluidNemotronBackend(modelsDirectory: directory)
        }
        self.requiresInstalledFiles = true
    }

    /// Test seam: drive the same engine logic with a fake backend.
    init(backend: any NemotronSegmentBackend, config: RolloverConfig = RolloverConfig()) {
        self.modelsBaseDirectory = ModelsDirectory.default
        self.config = config
        self.controller = NemotronRolloverController(config: config)
        self.makeBackend = { backend }
        self.requiresInstalledFiles = false
    }

    public func prepare() async throws {
        if prepared { return }
        // The installer is the source of truth for "downloaded models are
        // really there". Without this check FluidAudio would download on
        // load, ignoring allowCellular entirely.
        let installer = NemotronInstaller(modelsBaseDirectory: modelsBaseDirectory)
        if requiresInstalledFiles {
            guard installer.hasVerifiedFiles() else { throw SpeechError.modelMissing }
        }
        do {
            // Loading runs FluidAudio's encoder probe, so a successful
            // load is a real device test (relevant on A16). Failures
            // surface as `.modelFailed`; recording continues into the
            // safety file.
            // (Apple speech is a manual choice only, never automatic.)
            backend = try await makeBackend()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SpeechErrorMapping.asPrepareFailure(error)
        }
        if requiresInstalledFiles, !(await installer.isInstalled()) {
            installer.recordSelfTestPass()
        }
        prepared = true
    }

    public func start(locale: Locale) async throws -> AsyncThrowingStream<SpeechEvent, Error> {
        // The model knows English only. The phone's language says nothing
        // about the language of the lecture, so `locale` is not checked.
        if !prepared { try await prepare() }
        guard let backend else { throw SpeechError.engineUnavailable }
        guard !started else { throw SpeechError.engineUnavailable }

        controller.resetSession()
        do {
            try await backend.resetSegment()
        } catch {
            throw SpeechErrorMapping.map(error)
        }
        started = true
        finished = false
        quietSeconds = 0

        // Unbounded on purpose: settled words must never be dropped by a
        // buffering policy. Feed pacing bounds growth in practice.
        let stream = AsyncThrowingStream<SpeechEvent, Error>(bufferingPolicy: .unbounded) { continuation in
            self.continuation = continuation
        }
        return stream
    }

    public func feed(_ chunk: AudioChunk) async throws {
        guard started, !finished, let backend else { throw SpeechError.engineUnavailable }
        if controller.segmentSeconds > 0,
           chunk.startTime - controller.absoluteElapsedSeconds > 0.1 {
            try await rollover(backend: backend)
        }
        controller.alignSegmentStart(to: chunk.startTime)
        do {
            try await backend.process(samples: chunk.samples)
        } catch {
            fail(with: error)
            throw SpeechErrorMapping.map(error)
        }
        controller.feed(samples: chunk.samples)

        let live: [SegmentWord]
        do {
            live = try await backend.liveWords()
        } catch {
            fail(with: error)
            throw SpeechErrorMapping.map(error)
        }
        let isPause = pauseDetected(in: chunk, liveWords: live)
        let update = controller.update(liveWords: live, isPause: isPause)
        emit(update)

        if update.shouldRollover {
            try await rollover(backend: backend)
        }
    }

    public func finish() async throws {
        guard started, !finished else { return }
        finished = true
        guard let backend else {
            continuation?.finish()
            return
        }
        do {
            let words = try await backend.finishSegment()
            let remaining = controller.finishSegment(words: words)
            emitWords(remaining)
            _ = continuation?.yield(.partial(""))
            // Release the loaded model; the next session re-prepares.
            await backend.release()
            self.backend = nil
            prepared = false
        } catch {
            fail(with: error)
            throw SpeechErrorMapping.map(error)
        }
        continuation?.finish()
        continuation = nil
        started = false
    }

    // MARK: - Rollover

    /// A single quiet chunk can be the inside of a word, so quiet must last.
    /// In a noisy room it never gets quiet; there, no new words for a while
    /// means a pause.
    private func pauseDetected(in chunk: AudioChunk, liveWords: [SegmentWord]) -> Bool {
        if AudioMath.isQuiet(chunk.samples, threshold: config.quietThreshold) {
            quietSeconds += chunk.duration
        } else {
            quietSeconds = 0
        }
        let sinceLastWord = controller.segmentSeconds - (liveWords.last?.end ?? 0)
        return quietSeconds >= 0.3 || sinceLastWord > 1.5
    }

    private func rollover(backend: any NemotronSegmentBackend) async throws {
        do {
            let words = try await backend.finishSegment()
            let remaining = controller.finishSegment(words: words)
            emitWords(remaining)
            try await backend.resetSegment()
        } catch {
            fail(with: error)
            throw SpeechErrorMapping.map(error)
        }
        controller.beginNextSegment()
    }

    // MARK: - Emission

    private func emit(_ update: RolloverUpdate) {
        emitWords(update.settledWords)
        // Always send the current unsettled tail (possibly empty) so the
        // consumer's partial is replaced, never left stale.
        _ = continuation?.yield(.partial(update.partialText))
    }

    private func emitWords(_ words: [TranscriptWord]) {
        guard !words.isEmpty else { return }
        _ = continuation?.yield(.words(words))
    }

    private func fail(with error: Error) {
        finished = true
        continuation?.finish(throwing: SpeechErrorMapping.map(error))
        continuation = nil
    }
}
