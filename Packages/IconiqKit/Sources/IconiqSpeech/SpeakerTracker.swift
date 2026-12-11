import FluidAudio
import Foundation
import IconiqCore

/// Bounded FIFO of 16 kHz samples with an absolute start sample. Gaps in
/// the incoming timeline are silence-padded so frame numbers stay aligned;
/// overlaps are trimmed. Dropping from the front advances the start sample
/// by whole 10 ms frames only.
public struct SampleQueue: Equatable, Sendable {
    public private(set) var samples: [Float] = []
    public private(set) var startSample: Int64 = 0
    private var hasPosition = false

    public init() {}

    public var count: Int { samples.count }
    public var endSample: Int64 { startSample + Int64(samples.count) }

    public mutating func append(chunk: AudioChunk) {
        if !hasPosition {
            startSample = chunk.startSample
            hasPosition = true
        }
        if chunk.startSample > endSample {
            let gap = Int(min(Int64(160_000), chunk.startSample - endSample))
            samples.append(contentsOf: repeatElement(0, count: gap))
            // Any remaining gap is still silence for timeline purposes; if
            // it was huge the audio timeline jumped (route change), and
            // padding further only wastes memory. Advance the clock.
            if chunk.startSample > endSample {
                startSample = chunk.startSample - Int64(samples.count)
            }
        }
        // Trim any part of the chunk that overlaps samples already held.
        let chunkEnd = chunk.startSample + Int64(chunk.samples.count)
        let overlapEnd = min(chunkEnd, endSample)
        let skip = Int(max(0, min(Int64(chunk.samples.count), overlapEnd - chunk.startSample)))
        samples.append(contentsOf: chunk.samples.dropFirst(skip))
    }

    /// Drops oldest samples beyond `maximum`, rounded down to whole
    /// 10 ms frames (160 samples). Returns the number dropped.
    @discardableResult
    public mutating func dropExcess(maximum: Int) -> Int {
        guard samples.count > maximum else { return 0 }
        var drop = samples.count - maximum
        drop -= drop % 160
        guard drop > 0 else { return 0 }
        samples.removeFirst(drop)
        startSample += Int64(drop)
        return drop
    }

    /// Removes and returns up to `maximum` samples from the front.
    public mutating func pop(maximum: Int) -> (samples: [Float], startSample: Int64) {
        let count = min(maximum, samples.count)
        let taken = Array(samples.prefix(count))
        let start = startSample
        samples.removeFirst(count)
        startSample += Int64(count)
        return (taken, start)
    }
}

/// Maps the diarizer's fed-audio timeline onto absolute session frames
/// after drops. Dropped frames are recorded as breakpoints at the fed
/// index from which they are missing; a frame's absolute index is its fed
/// index plus every drop recorded at or before it.
public struct FrameRebaser: Sendable {
    public private(set) var droppedFrames: Int = 0
    private var breakpoints: [(fedIndex: Int, offset: Int)] = [(fedIndex: 0, offset: 0)]

    public init() {}

    public mutating func recordDrop(frames: Int, atFedIndex fedIndex: Int) {
        guard frames > 0 else { return }
        droppedFrames += frames
        if let last = breakpoints.last, last.fedIndex == fedIndex {
            breakpoints[breakpoints.count - 1] = (fedIndex: fedIndex, offset: droppedFrames)
            return
        }
        breakpoints.append((fedIndex: fedIndex, offset: droppedFrames))
    }

    public func offset(atFedIndex fedIndex: Int) -> Int {
        var result = 0
        for entry in breakpoints {
            if entry.fedIndex <= fedIndex { result = entry.offset }
        }
        return result
    }

    public func absoluteFrame(fedIndex: Int) -> Int {
        fedIndex + offset(atFedIndex: fedIndex)
    }

    /// Splits a fed-frame range [start, start+count) at breakpoints,
    /// returning (fedOffset, frameCount, absoluteFirstFrame) pieces.
    public func segments(fedStart: Int, frameCount: Int) -> [(fedOffset: Int, frameCount: Int, absoluteFirstFrame: Int)] {
        guard frameCount > 0 else { return [] }
        var cuts = [fedStart]
        for entry in breakpoints where entry.fedIndex > fedStart && entry.fedIndex < fedStart + frameCount {
            cuts.append(entry.fedIndex)
        }
        cuts.sort()
        var result: [(fedOffset: Int, frameCount: Int, absoluteFirstFrame: Int)] = []
        for (index, cut) in cuts.enumerated() {
            let end = index + 1 < cuts.count ? cuts[index + 1] : fedStart + frameCount
            result.append((
                fedOffset: cut - fedStart,
                frameCount: end - cut,
                absoluteFirstFrame: absoluteFrame(fedIndex: cut)))
        }
        return result
    }
}

/// Live speaker tracking with FluidAudio's Nemotron-3 diarizer preset
/// `fast32-split-w8a8`, emitting `SpeakerFrames` (10 ms, absolute
/// `firstFrame`).
///
/// `feed` never blocks the caller on diarization: it only enqueues audio
/// (bounded — 8 seconds) and signals a worker. If the worker falls behind,
/// the oldest queued audio is dropped, frame numbers are rebased so they
/// stay absolute, and the stream continues. Speech is never affected.
public actor SpeakerTracker: SpeakerTracking {
    /// Pending audio cap before oldest audio is dropped.
    public static let maxPendingSamples = 8 * AudioChunk.sampleRate
    /// Samples handed to the diarizer per worker batch (100 ms).
    static let batchSamples = 1_600

    private let modelsBaseDirectory: URL

    private var diarizer: Nemotron3Diarizer?
    private var prepared = false
    private var started = false
    private var finished = false

    private var queue = SampleQueue()
    private var rebaser = FrameRebaser()
    private var fedSamples: Int64 = 0
    private var emittedFedFrames: Int = 0

    private var continuation: AsyncThrowingStream<SpeakerFrames, Error>.Continuation?
    private var worker: Task<Void, Never>?
    private var workSignal: AsyncStream<Void>.Continuation?

    public init(modelsBaseDirectory: URL = ModelsDirectory.default) {
        self.modelsBaseDirectory = modelsBaseDirectory
    }

    public func prepare() async throws {
        if prepared { return }
        let installer = SpeakerFocusInstaller(modelsBaseDirectory: modelsBaseDirectory)
        guard installer.hasVerifiedFiles() else { throw SpeechError.modelMissing }
        guard let preset = SpeakerFocusInstaller.presetConfig else {
            throw SpeechError.modelFailed("Speaker model preset unavailable")
        }
        do {
            // `.cpuAndNeuralEngine`, never the `.all` default: GPU work is
            // not safe in the background while the screen is locked.
            let models = try await Nemotron3Models.loadFromHuggingFace(
                config: preset,
                cacheDirectory: modelsBaseDirectory,
                computeUnits: .cpuAndNeuralEngine)
            let loaded = Nemotron3Diarizer(config: preset, models: models)
            // One silent inference: loading alone does not prove the
            // model can run on this chip (A16 risk). Failures surface as
            // `.modelFailed` so tracking can be dropped without losing
            // the recording.
            loaded.reset()
            loaded.appendAudio([Float](repeating: 0, count: 16_000))
            _ = try loaded.processBufferedAudio()
            _ = try loaded.finishStream()
            loaded.reset()
            diarizer = loaded
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SpeechErrorMapping.asPrepareFailure(error)
        }
        if !(await installer.isInstalled()) {
            installer.recordSelfTestPass()
        }
        prepared = true
    }

    public func start() async throws -> AsyncThrowingStream<SpeakerFrames, Error> {
        if !prepared { try await prepare() }
        guard !started, let diarizer else { throw SpeechError.engineUnavailable }
        diarizer.reset()
        queue = SampleQueue()
        rebaser = FrameRebaser()
        fedSamples = 0
        emittedFedFrames = 0
        finished = false
        started = true

        // Dropping happens in the bounded audio queue (oldest diarization
        // work first); the stream itself must not reorder/drop silently.
        let stream = AsyncThrowingStream<SpeakerFrames, Error>(bufferingPolicy: .unbounded) { continuation in
            self.continuation = continuation
        }
        let (signals, signalContinuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .unbounded)
        self.workSignal = signalContinuation
        worker = Task { [weak self] in
            for await _ in signals {
                await self?.processPending(final: false)
            }
        }
        return stream
    }

    public func feed(_ chunk: AudioChunk) async throws {
        guard started, !finished else { throw SpeechError.engineUnavailable }
        queue.append(chunk: chunk)
        let dropped = queue.dropExcess(maximum: Self.maxPendingSamples)
        if dropped > 0 {
            rebaser.recordDrop(frames: dropped / 160, atFedIndex: Int(fedSamples) / 160)
        }
        _ = workSignal?.yield(())
    }

    public func finish() async throws {
        guard started, !finished else { return }
        finished = true
        await processPending(final: true)
        workSignal?.finish()
        workSignal = nil
        await worker?.value
        worker = nil
        continuation?.finish()
        continuation = nil
        started = false
        // Release the loaded diarizer/model; the next start re-prepares.
        diarizer = nil
        prepared = false
    }

    // MARK: - Worker

    private func processPending(final: Bool) async {
        guard let diarizer else { return }
        do {
            if final {
                try feedAllQueued(to: diarizer)
                let results = try diarizer.finishStream()
                emit(results)
            } else {
                var progressed = true
                while progressed {
                    progressed = try feedNextBatch(to: diarizer)
                }
                let results = try diarizer.processBufferedAudio()
                emit(results)
            }
        } catch {
            continuation?.finish(throwing: SpeechErrorMapping.map(error))
            continuation = nil
        }
    }

    /// Feeds one batch (or the whole queue when final). Returns true if a
    /// batch was fed.
    private func feedNextBatch(to diarizer: Nemotron3Diarizer) throws -> Bool {
        guard queue.count >= Self.batchSamples else { return false }
        let batch = queue.pop(maximum: Self.batchSamples)
        diarizer.appendAudio(batch.samples)
        fedSamples += Int64(batch.samples.count)
        return true
    }

    private func feedAllQueued(to diarizer: Nemotron3Diarizer) throws {
        while queue.count > 0 {
            let batch = queue.pop(maximum: Self.batchSamples)
            diarizer.appendAudio(batch.samples)
            fedSamples += Int64(batch.samples.count)
        }
    }

    private func emit(_ results: [Nemotron3ChunkResult]) {
        for result in results {
            let pieces = rebaser.segments(fedStart: emittedFedFrames, frameCount: result.frameCount)
            for piece in pieces {
                let start = piece.fedOffset * result.numSpeakers
                let end = (piece.fedOffset + piece.frameCount) * result.numSpeakers
                guard end <= result.probabilities.count else { continue }
                let probabilities = Array(result.probabilities[start..<end])
                let frames = SpeakerFrames(
                    firstFrame: piece.absoluteFirstFrame,
                    slotCount: result.numSpeakers,
                    probabilities: probabilities)
                _ = continuation?.yield(frames)
            }
            emittedFedFrames += result.frameCount
        }
    }
}
