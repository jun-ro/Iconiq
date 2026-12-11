import Foundation
import Observation

/// What the speech engine is doing, shown plainly in the interface. Recording
/// itself never stops because of any of these states: the safety audio keeps
/// the words recoverable.
public enum SpeechLiveState: Equatable, Sendable {
    case idle
    case live
    /// Engine failed; text is missing from `gapStart` until transcription resumes.
    case restarting(attempt: Int, gapStart: TimeInterval)
    /// No model is installed for the chosen engine. Nothing retries silently.
    case modelMissing(gapStart: TimeInterval)
    /// Restart attempts ran out. The gap is filled from the safety audio later.
    case failed(gapStart: TimeInterval)
    /// Thermal pressure stopped speech (it goes last, after diarization).
    case suspendedThermal(gapStart: TimeInterval)
    case finished
}

// MARK: - Pipeline actor (builder + attributor, off the main actor)

struct PipelineOutput: Sendable {
    var segments: [TranscriptSegment] = []
    var newSegmentIDs: Set<Int> = []
    var changedSegmentIDs: Set<Int> = []
    var lastSettledEnd: TimeInterval = 0
    var heardSecondsBySlot: [Int: TimeInterval] = [:]
    var activeSlot: Int? = nil
}

actor SegmentPipeline {
    private var builder: SegmentBuilder
    private var attributor: SpeakerAttributor
    private var lastSettledEnd: TimeInterval = 0

    init() {
        builder = SegmentBuilder()
        attributor = SpeakerAttributor()
    }

    var bufferedFrameCount: Int { attributor.bufferedFrameCount }
    var pendingSegmentCount: Int { attributor.pendingSegmentCount }
    var pendingWordCount: Int { builder.pendingWordCount }
    var heardSecondsBySlot: [Int: TimeInterval] { attributor.heardSecondsBySlot }

    func appendWords(_ words: [TranscriptWord]) -> PipelineOutput {
        for word in words { lastSettledEnd = max(lastSettledEnd, word.end) }
        let closed = builder.append(contentsOf: words)
        return output(from: attributor.label(closed), closedIDs: Set(closed.map(\.id)))
    }

    func addFrames(_ frames: SpeakerFrames) -> PipelineOutput {
        let changed = attributor.addFrames(frames)
        var out = baseOutput()
        out.segments = changed
        out.changedSegmentIDs = Set(changed.map(\.id))
        return out
    }

    func flushOlderThan(_ now: TimeInterval) -> PipelineOutput {
        let closed = builder.flushOlderThan(now)
        return output(from: attributor.label(closed), closedIDs: Set(closed.map(\.id)))
    }

    /// Flushes the builder and decides every pending word from buffered frames.
    func flushFinal() -> PipelineOutput {
        let closed = builder.flush()
        let labelled = attributor.label(closed)
        let decided = attributor.finalize()
        var byID: [Int: TranscriptSegment] = [:]
        for segment in labelled { byID[segment.id] = segment }
        for segment in decided { byID[segment.id] = segment }
        var out = baseOutput()
        out.segments = byID.values.sorted { $0.id < $1.id }
        out.newSegmentIDs = Set(closed.map(\.id))
        out.changedSegmentIDs = Set(out.segments.map(\.id)).subtracting(out.newSegmentIDs)
        return out
    }

    private func output(from segments: [TranscriptSegment], closedIDs: Set<Int>) -> PipelineOutput {
        var out = baseOutput()
        out.segments = segments
        for segment in segments {
            if closedIDs.contains(segment.id) {
                out.newSegmentIDs.insert(segment.id)
            } else {
                out.changedSegmentIDs.insert(segment.id)
            }
        }
        return out
    }

    private func baseOutput() -> PipelineOutput {
        PipelineOutput(
            lastSettledEnd: lastSettledEnd,
            heardSecondsBySlot: attributor.heardSecondsBySlot,
            activeSlot: attributor.activeSlot
        )
    }
}

// MARK: - Engine box

/// Holds the current engines so detached feed loops can swap them without
/// touching main-actor state. Every swap bumps a generation counter so stale
/// failure reports from a previous engine are ignored.
actor EngineBox {
    private(set) var engine: (any SpeechEngine)?
    private(set) var tracker: (any SpeakerTracking)?
    private(set) var generation = 0
    private(set) var trackerGeneration = 0

    func setEngine(_ engine: (any SpeechEngine)?) -> Int {
        self.engine = engine
        generation += 1
        return generation
    }

    func setTracker(_ tracker: (any SpeakerTracking)?) -> Int {
        self.tracker = tracker
        trackerGeneration += 1
        return trackerGeneration
    }
}

// MARK: - Audio ring buffer (bounded, for voice embeddings only)

struct AudioRingBuffer: Sendable {
    /// Seconds of audio kept. Embeddings only need the last few seconds.
    var windowSeconds: TimeInterval = 30
    private(set) var samples: [Float] = []
    private(set) var startSample: Int64 = 0

    var startTime: TimeInterval { Double(startSample) / Double(AudioChunk.sampleRate) }
    var endTime: TimeInterval { startTime + Double(samples.count) / Double(AudioChunk.sampleRate) }

    mutating func append(_ chunk: AudioChunk) {
        let expected = startSample + Int64(samples.count)
        if !samples.isEmpty, chunk.startSample != expected {
            // A hole (pause handled elsewhere, drop): restart the window.
            samples.removeAll(keepingCapacity: true)
        }
        if samples.isEmpty { startSample = chunk.startSample }
        samples.append(contentsOf: chunk.samples)
        let maxSamples = Int(windowSeconds * Double(AudioChunk.sampleRate))
        if samples.count > maxSamples {
            let drop = samples.count - maxSamples
            samples.removeFirst(drop)
            startSample += Int64(drop)
        }
    }

    /// Samples between session times `start`...`end`, clamped to the buffer.
    func extract(from start: TimeInterval, to end: TimeInterval) -> [Float] {
        let rate = Double(AudioChunk.sampleRate)
        let lo = max(0, Int((start - startTime) * rate))
        let hi = min(samples.count, Int((end - startTime) * rate))
        guard lo < hi else { return [] }
        return Array(samples[lo..<hi])
    }

    mutating func prune(before time: TimeInterval) {
        guard time > startTime else { return }
        let drop = min(samples.count, Int((time - startTime) * Double(AudioChunk.sampleRate)))
        guard drop > 0 else { return }
        samples.removeFirst(drop)
        startSample += Int64(drop)
    }
}

// MARK: - LiveSession

/// One live lecture. Capture chunks fan out to the speech engine and the
/// optional speaker tracker through bounded queues (diarization drops first);
/// settled words flow through `SegmentPipeline` to the store, the notes
/// writer and the cleaner. Engine failures never stop recording and never
/// fall back to Apple speech: the gap is remembered and filled from the
/// safety audio by `SessionFinisher`.
@MainActor
@Observable
public final class LiveSession: LiveSessionControlling {
    public private(set) var meta: SessionMeta
    public private(set) var status: RecordingStatus = .preparing
    public private(set) var elapsed: TimeInterval = 0
    /// Driven by capture level events (~20/s). Only this property changes,
    /// so observers of other state are not redrawn.
    public private(set) var level: Float = 0
    public private(set) var activeSlot: Int? = nil
    public private(set) var segments: [TranscriptSegment] = []
    public private(set) var hiddenWords: [Int: Set<Int>] = [:]
    public private(set) var partialText: String = ""
    public private(set) var notes: LectureNotes = LectureNotes()
    public private(set) var notesStatus: NotesStatus = .idle
    public private(set) var speakerFocus: SpeakerFocusStatus = .off
    public private(set) var suggestion: VoiceSuggestion? = nil

    /// Engine health, separate from recording status (which stays `.recording`).
    public private(set) var speechState: SpeechLiveState = .idle
    public private(set) var isFinished = false
    public private(set) var lastRouteChange: String? = nil

    // Testable counters (internal on purpose).
    var droppedSpeechChunkCount = 0
    var droppedTrackerChunkCount = 0
    var bufferedAudioSampleCount: Int { ring.samples.count }
    var recentSegmentCountForVoice: Int { recentSegments.count }
    let pipeline = SegmentPipeline()

    private let deps: AppDependencies
    private let cleanupEnabled: Bool
    private let speakerFocusEnabled: Bool
    private var recovery: SessionRecovery

    private var capture: (any AudioCapturing)?
    private let box = EngineBox()
    private let speechQueue = BoundedQueue<AudioChunk>(capacity: 120)
    private let trackerQueue = BoundedQueue<AudioChunk>(capacity: 30)
    private let writerQueue = BoundedQueue<TranscriptSegment>(capacity: 500)
    private let notesQueue = BoundedQueue<[TranscriptSegment]>(capacity: 200)

    private var captureTask: Task<Void, Never>?
    private var speechFeedTask: Task<Void, Never>?
    private var speechEventTask: Task<Void, Never>?
    private var trackerFeedTask: Task<Void, Never>?
    private var trackerEventTask: Task<Void, Never>?
    private var notesStreamTask: Task<Void, Never>?
    private var notesWriterTask: Task<Void, Never>?
    private var writerTask: Task<Void, Never>?
    private var tickerTask: Task<Void, Never>?
    private var thermalTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    private var voiceTask: Task<Void, Never>?
    private var metaSaveTask: Task<Void, Never>?

    private var isDiscarded = false
    private var isFinishing = false
    private var userPaused = false
    private var started = false

    private var speechGeneration = 0
    private var restartAttempts = 0
    private static let maxRestartAttempts = 3
    private var lastSettledEnd: TimeInterval = 0
    private var writerFailed = false
    private var writerEnqueued = 0
    private var writerProcessed = 0

    private var trackerActive = false
    private var trackerFailed = false
    private var trackerThermalSuspended = false
    private var speechThermalSuspended = false
    private var thermalClearReadings = 0

    private var segmentIndexByID: [Int: Int] = [:]
    private var pendingRelabels: [Int: TranscriptSegment] = [:]
    private var lastRelabelFlush: Date = .distantPast
    private var lastRecoverySave: Date = .distantPast

    private var ring = AudioRingBuffer()
    private var recentSegments: [TranscriptSegment] = []
    private var cleanSecondsBySlot: [Int: TimeInterval] = [:]
    private var countedCleanBySegment: [Int: [Int: TimeInterval]] = [:]
    private var askedSlots: Set<Int> = []
    private var attemptedSlots: Set<Int> = []
    private var voiceEmbeddingInFlight = false

    /// Set by `AppController`: called once after `finish()` has saved, so the
    /// finisher can continue the session without blocking this return.
    var onFinished: (@Sendable (UUID) -> Void)?

    public init(deps: AppDependencies, meta: SessionMeta, cleanupEnabled: Bool, speakerFocusEnabled: Bool) {
        self.deps = deps
        self.meta = meta
        self.cleanupEnabled = cleanupEnabled
        self.speakerFocusEnabled = speakerFocusEnabled
        self.recovery = SessionRecoveryStore.load(from: deps.sessionDirectory(meta.id))
    }

    /// Start time of the oldest unfilled gap, if any.
    public var unfilledGapStart: TimeInterval? {
        recovery.gaps.first(where: { !$0.filled })?.start
    }

    // MARK: Start

    /// Starts capture, notes, and (when a model is available) speech and
    /// speaker tracking. Throws only when capture itself cannot start;
    /// engine and tracker failures are absorbed into visible state.
    public func start() async throws {
        guard !started, !isDiscarded else { return }
        started = true
        let directory = deps.sessionDirectory(meta.id)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        persistRecovery()

        let capture = deps.makeCapture(deps.safetyAudioURL(meta.id))
        self.capture = capture
        let captureStream = try await capture.start()
        status = .recording

        startNotesStream()
        startWriter()
        startNotesWriter()
        startFeeds()
        startTicker()
        startThermalWatch()

        captureTask = Task { [weak self] in
            do {
                for try await event in captureStream {
                    guard let self, !self.isDiscarded else { break }
                    await self.handleCaptureEvent(event)
                }
            } catch {
                guard let self, !self.isDiscarded, !self.isFinishing else { return }
                self.status = .failed(String(describing: error))
                self.openGap(at: self.lastSettledEnd)
                self.persistRecovery()
            }
        }

        await startSpeechEngine()
        if speakerFocusEnabled {
            await startTracker()
        }
        updateSpeakerFocusStatus()
    }

    // MARK: Capture events

    private func handleCaptureEvent(_ event: CaptureEvent) async {
        switch event {
        case .audio(let chunk):
            let end = chunk.startTime + chunk.duration
            if end > elapsed { elapsed = end }
            ring.append(chunk)
            if await speechQueue.enqueue(chunk) == false {
                droppedSpeechChunkCount += 1
                openGap(at: lastSettledEnd)
            }
            if trackerActive {
                if await trackerQueue.enqueue(chunk) == false {
                    // Diarization drops first; speech already queued above.
                    droppedTrackerChunkCount += 1
                }
            }
        case .level(let value):
            level = min(1, max(0, value))
        case .interrupted:
            if !userPaused { status = .interrupted }
            level = 0
        case .resumed:
            if !userPaused { status = .recording }
        case .routeChanged(let name):
            // The capture owns the route; chunk `startSample` stays
            // authoritative, so session time needs no correction here.
            lastRouteChange = name
        }
    }

    // MARK: Pause / resume

    public func pause() {
        guard status == .recording || status == .interrupted, !isDiscarded, !isFinishing else { return }
        userPaused = true
        status = .paused
        let capture = self.capture
        Task { await capture?.pause() }
    }

    public func resume() {
        guard (userPaused || status == .paused || status == .interrupted), !isDiscarded, !isFinishing else { return }
        userPaused = false
        let capture = self.capture
        Task { [weak self] in
            do {
                try await capture?.resume()
                guard let self, !self.isDiscarded else { return }
                if self.status == .paused || self.status == .interrupted { self.status = .recording }
            } catch {
                guard let self, !self.isDiscarded else { return }
                self.status = .failed(String(describing: error))
            }
        }
    }

    // MARK: Feeds (detached, off the main actor)

    private func startFeeds() {
        let speechQueue = self.speechQueue
        let box = self.box
        speechFeedTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let chunk = await speechQueue.dequeue() else { break }
                guard let engine = await box.engine else { continue }
                do {
                    try await engine.feed(chunk)
                } catch {
                    let generation = await box.generation
                    await MainActor.run { self?.handleEngineFailure(error, generation: generation) }
                }
            }
        }
        let trackerQueue = self.trackerQueue
        trackerFeedTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let chunk = await trackerQueue.dequeue() else { break }
                guard let tracker = await box.tracker else { continue }
                do {
                    try await tracker.feed(chunk)
                } catch {
                    let generation = await box.trackerGeneration
                    await MainActor.run { self?.handleTrackerFailure(generation: generation) }
                }
            }
        }
    }

    // MARK: Speech engine lifecycle

    private func startSpeechEngine() async {
        let engine = deps.makeEngine(meta.engine)
        do {
            try await engine.prepare()
        } catch let error as SpeechError where error == .modelMissing {
            openGap(at: lastSettledEnd)
            speechState = .modelMissing(gapStart: lastSettledEnd)
            persistRecovery()
            return
        } catch {
            await registerSpeechFailure(error)
            return
        }
        await launchSpeechEngine(engine)
    }

    /// Prepares, starts and wires one engine. Returns false when it could
    /// not start; the caller decides about restarts.
    @discardableResult
    private func launchSpeechEngine(_ engine: any SpeechEngine) async -> Bool {
        let stream: AsyncThrowingStream<SpeechEvent, Error>
        do {
            stream = try await engine.start(locale: Locale.current)
        } catch let error as SpeechError where error == .modelMissing {
            openGap(at: lastSettledEnd)
            speechState = .modelMissing(gapStart: lastSettledEnd)
            persistRecovery()
            return false
        } catch {
            await registerSpeechFailure(error)
            return false
        }
        let generation = await box.setEngine(engine)
        speechGeneration = generation
        if !speechThermalSuspended { speechState = .live }
        let generationAtStart = generation
        speechEventTask = Task { [weak self] in
            do {
                for try await event in stream {
                    guard let self, !self.isDiscarded else { break }
                    await self.handleSpeechEvent(event, generation: generationAtStart)
                }
                guard let self, !self.isDiscarded, !self.isFinishing else { return }
                self.handleEngineFailure(SpeechError.engineUnavailable, generation: generationAtStart)
            } catch {
                guard let self, !self.isDiscarded, !self.isFinishing else { return }
                self.handleEngineFailure(error, generation: generationAtStart)
            }
        }
        return true
    }

    private func handleSpeechEvent(_ event: SpeechEvent, generation: Int) async {
        guard generation == speechGeneration, !isDiscarded else { return }
        switch event {
        case .partial(let text):
            partialText = text
        case .words(let words):
            guard !words.isEmpty else { return }
            if let first = words.first {
                closeOpenGap(atOrBefore: first.start)
            }
            partialText = ""
            restartAttempts = 0
            let output = await pipeline.appendWords(words)
            lastSettledEnd = max(lastSettledEnd, output.lastSettledEnd)
            await handlePipelineOutput(output)
            updateSpeakers(heard: output.heardSecondsBySlot)
        }
    }

    private func registerSpeechFailure(_ error: Error) async {
        let generation = await box.setEngine(nil)
        speechGeneration = generation
        handleEngineFailure(error, generation: generation)
    }

    /// One failure path for feed throws, stream throws and unexpected ends.
    /// Stale generations and terminal states are ignored, so a double report
    /// cannot double-count a restart.
    private func handleEngineFailure(_ error: Error, generation: Int) {
        guard !isDiscarded, !isFinishing, generation == speechGeneration else { return }
        // Invalidate this generation so late events from the dead engine drop.
        // -999 is the sentinel the restart path reports prepare failures with.
        speechGeneration = -999
        Task { _ = await self.box.setEngine(nil) }
        openGap(at: lastSettledEnd)
        persistRecovery()
        if let speechError = error as? SpeechError, speechError == .modelMissing {
            speechState = .modelMissing(gapStart: lastSettledEnd)
            return
        }
        if speechThermalSuspended {
            speechState = .suspendedThermal(gapStart: unfilledGapStart ?? lastSettledEnd)
            return
        }
        guard restartAttempts < Self.maxRestartAttempts else {
            speechState = .failed(gapStart: unfilledGapStart ?? lastSettledEnd)
            return
        }
        restartAttempts += 1
        let attempt = restartAttempts
        speechState = .restarting(attempt: attempt, gapStart: unfilledGapStart ?? lastSettledEnd)
        let delay = min(8.0, pow(2.0, Double(attempt - 1)))
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            guard let self else { return }
            try? await self.deps.clock.sleep(delay)
            guard !self.isDiscarded, !self.isFinishing, !self.speechThermalSuspended else { return }
            let engine = self.deps.makeEngine(self.meta.engine)
            do {
                try await engine.prepare()
            } catch {
                // Report with the sentinel generation so the attempt counts.
                self.handleEngineFailure(error, generation: -999)
                return
            }
            await self.launchSpeechEngine(engine)
        }
    }

    // MARK: Speaker tracker lifecycle

    private func startTracker() async {
        guard let tracker = deps.makeSpeakerTracker() else {
            speakerFocus = .off
            return
        }
        let stream: AsyncThrowingStream<SpeakerFrames, Error>
        do {
            try await tracker.prepare()
            stream = try await tracker.start()
        } catch {
            trackerFailed = true
            trackerActive = false
            updateSpeakerFocusStatus()
            return
        }
        await adoptTracker(tracker, stream: stream)
    }

    private func adoptTracker(_ tracker: any SpeakerTracking, stream: AsyncThrowingStream<SpeakerFrames, Error>) async {
        let generation = await box.setTracker(tracker)
        trackerActive = true
        trackerFailed = false
        updateSpeakerFocusStatus()
        trackerEventTask = Task { [weak self] in
            do {
                for try await frames in stream {
                    guard let self, !self.isDiscarded else { break }
                    await self.handleFrames(frames, generation: generation)
                }
                guard let self, !self.isDiscarded, !self.isFinishing else { return }
                self.handleTrackerFailure(generation: generation)
            } catch {
                guard let self, !self.isDiscarded, !self.isFinishing else { return }
                self.handleTrackerFailure(generation: generation)
            }
        }
    }

    private func handleFrames(_ frames: SpeakerFrames, generation: Int) async {
        guard trackerActive, !isDiscarded else { return }
        let output = await pipeline.addFrames(frames)
        activeSlot = output.activeSlot
        await handlePipelineOutput(output)
        updateSpeakers(heard: output.heardSecondsBySlot)
    }

    private func handleTrackerFailure(generation: Int) {
        guard !isDiscarded, !isFinishing, !trackerThermalSuspended else { return }
        trackerActive = false
        trackerFailed = true
        Task { _ = await self.box.setTracker(nil) }
        updateSpeakerFocusStatus()
    }

    private func suspendTracker() async {
        guard trackerActive else { return }
        trackerThermalSuspended = true
        trackerActive = false
        if let tracker = await box.tracker {
            Task.detached(priority: .utility) { try? await tracker.finish() }
        }
        _ = await box.setTracker(nil)
        trackerEventTask?.cancel()
        trackerEventTask = nil
        updateSpeakerFocusStatus()
    }

    private func resumeTracker() async {
        guard trackerThermalSuspended, !isDiscarded, !isFinishing else { return }
        trackerThermalSuspended = false
        await startTracker()
    }

    private func suspendSpeech() async {
        guard case .live = speechState else { return }
        speechThermalSuspended = true
        speechGeneration = -1
        _ = await box.setEngine(nil)
        speechEventTask?.cancel()
        speechEventTask = nil
        openGap(at: lastSettledEnd)
        speechState = .suspendedThermal(gapStart: lastSettledEnd)
        persistRecovery()
    }

    private func resumeSpeech() async {
        guard speechThermalSuspended, !isDiscarded, !isFinishing else { return }
        speechThermalSuspended = false
        let engine = deps.makeEngine(meta.engine)
        do {
            try await engine.prepare()
            await launchSpeechEngine(engine)
        } catch {
            speechThermalSuspended = true
            speechState = .suspendedThermal(gapStart: unfilledGapStart ?? lastSettledEnd)
        }
    }

    private func updateSpeakerFocusStatus() {
        if trackerFailed {
            speakerFocus = .failed
        } else if trackerThermalSuspended {
            speakerFocus = .suspended
        } else if trackerActive {
            speakerFocus = meta.focusedSlot == nil ? .listening : .active
        } else {
            speakerFocus = speakerFocusEnabled ? .listening : .off
            if !speakerFocusEnabled { speakerFocus = .off }
        }
    }

    // MARK: Thermal

    private func startThermalWatch() {
        let stream = deps.thermalStates()
        thermalTask = Task { [weak self] in
            for await state in stream {
                guard let self, !self.isDiscarded, !self.isFinishing else { break }
                await self.handleThermal(state)
            }
        }
    }

    private func handleThermal(_ state: ProcessInfo.ThermalState) async {
        switch state {
        case .serious:
            thermalClearReadings = 0
            if trackerActive { await suspendTracker() }
        case .critical:
            thermalClearReadings = 0
            if trackerActive { await suspendTracker() }
            await suspendSpeech()
        default:
            // Hysteresis: two consecutive cooler readings before resuming.
            if trackerThermalSuspended || speechThermalSuspended {
                thermalClearReadings += 1
                if thermalClearReadings >= 2 {
                    thermalClearReadings = 0
                    if speechThermalSuspended { await resumeSpeech() }
                    if trackerThermalSuspended { await resumeTracker() }
                }
            }
        }
    }

    // MARK: Notes stream + writers

    private func startNotesStream() {
        let sessionID = meta.id
        notesStreamTask = Task { [weak self] in
            let stream = await self?.deps.notes.start(session: sessionID, notes: self?.notes)
            guard let stream else { return }
            for await event in stream {
                guard let self, !self.isDiscarded else { break }
                switch event {
                case .notes(let newNotes): self.notes = newNotes
                case .status(let newStatus): self.notesStatus = newStatus
                }
            }
        }
    }

    private func startNotesWriter() {
        let queue = notesQueue
        notesWriterTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let segments = await queue.dequeue() else { break }
                guard let self, !self.isDiscarded else { break }
                await self.deps.notes.add(segments, focusedSlot: self.meta.focusedSlot)
            }
        }
    }

    private func startWriter() {
        let queue = writerQueue
        let deps = self.deps
        let sessionID = meta.id
        writerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let first = await queue.dequeue() else { break }
                var batch: [TranscriptSegment] = [first]
                while batch.count < 50, let next = await queue.tryDequeue() {
                    batch.append(next)
                }
                // Coalesce within the batch: last version of an id wins.
                var byID: [Int: TranscriptSegment] = [:]
                var order: [Int] = []
                for segment in batch {
                    if byID[segment.id] == nil { order.append(segment.id) }
                    byID[segment.id] = segment
                }
                let deduped = order.compactMap { byID[$0] }
                do {
                    try await deps.store.append(deduped, to: sessionID)
                } catch {
                    // One retry, then mark degraded; finish() re-appends all.
                    try? await deps.clock.sleep(0.5)
                    do {
                        try await deps.store.append(deduped, to: sessionID)
                    } catch {
                        await MainActor.run { self?.writerFailed = true }
                    }
                }
                await MainActor.run { self?.writerProcessed += batch.count }
            }
        }
    }

    private func enqueueWrite(_ segment: TranscriptSegment) async {
        if await writerQueue.enqueue(segment) {
            writerEnqueued += 1
        } else {
            // Queue full is a lost-write risk: record it so finish()
            // re-appends the whole transcript before returning.
            writerFailed = true
        }
    }

    private func flushRelabels() async {
        guard !pendingRelabels.isEmpty else { return }
        let batch = pendingRelabels.values.sorted { $0.id < $1.id }
        pendingRelabels.removeAll()
        lastRelabelFlush = deps.clock.now()
        for segment in batch { await enqueueWrite(segment) }
    }

    // MARK: Segment handling

    private func handlePipelineOutput(_ output: PipelineOutput) async {
        guard !isDiscarded else { return }
        lastSettledEnd = max(lastSettledEnd, output.lastSettledEnd)
        var newSegments: [TranscriptSegment] = []
        for segment in output.segments {
            mergeSegment(segment)
            if output.newSegmentIDs.contains(segment.id) {
                newSegments.append(segment)
                await enqueueWrite(segment)
                updateCleanCounting(segment)
                startCleanup(segment)
            } else if output.changedSegmentIDs.contains(segment.id) {
                pendingRelabels[segment.id] = segment
                updateCleanCounting(segment)
            }
        }
        if !newSegments.isEmpty {
            _ = await notesQueue.enqueue(newSegments)
            // Keep the batch used for voice extraction bounded.
            recentSegments.append(contentsOf: newSegments)
            pruneRecentSegments()
        }
        maybeSuggestVoice()
    }

    private func mergeSegment(_ segment: TranscriptSegment) {
        if let index = segmentIndexByID[segment.id], segments.indices.contains(index) {
            segments[index] = segment
            return
        }
        // Keep `segments` sorted by id even when the speech, frames and
        // ticker paths interleave their results on the main actor.
        if let last = segments.last, last.id > segment.id {
            var lo = 0
            var hi = segments.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if segments[mid].id < segment.id { lo = mid + 1 } else { hi = mid }
            }
            segments.insert(segment, at: lo)
            for index in lo..<segments.count {
                segmentIndexByID[segments[index].id] = index
            }
        } else {
            segmentIndexByID[segment.id] = segments.count
            segments.append(segment)
        }
    }

    private func startCleanup(_ segment: TranscriptSegment) {
        guard cleanupEnabled, let cleaner = deps.cleaner else { return }
        let engineID = meta.engine
        Task.detached(priority: .utility) { [weak self] in
            let hidden = (try? await cleaner.hiddenWords(in: segment, engine: engineID)) ?? []
            await MainActor.run { [weak self] in
                guard let self, !self.isDiscarded, !hidden.isEmpty else { return }
                self.hiddenWords[segment.id] = hidden
            }
        }
    }

    private func updateSpeakers(heard: [Int: TimeInterval]) {
        guard !heard.isEmpty else { return }
        for (slot, seconds) in heard {
            if let index = meta.speakers.firstIndex(where: { $0.slot == slot }) {
                meta.speakers[index].heardSeconds = seconds
            } else {
                meta.speakers.append(SessionSpeaker(slot: slot, heardSeconds: seconds))
            }
        }
        meta.speakers.sort { $0.slot < $1.slot }
    }

    private func pruneRecentSegments() {
        let cutoff = elapsed - 35
        while let first = recentSegments.first, first.end < cutoff {
            recentSegments.removeFirst()
        }
        if recentSegments.count > 2_000 {
            recentSegments.removeFirst(recentSegments.count - 2_000)
        }
    }

    // MARK: Ticker (5-second disk guarantee, relabel batches, bookkeeping)

    private func startTicker() {
        tickerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                try? await self.deps.clock.sleep(1)
                guard !self.isDiscarded, !self.isFinishing else { break }
                await self.tick()
            }
        }
    }

    private func tick() async {
        let flushed = await pipeline.flushOlderThan(elapsed)
        if !flushed.segments.isEmpty { await handlePipelineOutput(flushed) }
        if deps.clock.now().timeIntervalSince(lastRelabelFlush) >= 2 {
            await flushRelabels()
        }
        ring.prune(before: elapsed - 35)
        pruneRecentSegments()
        pruneCleanCounts()
        if deps.clock.now().timeIntervalSince(lastRecoverySave) >= 5 {
            persistRecovery()
        }
    }

    private func pruneCleanCounts() {
        let cutoff = elapsed - 90
        countedCleanBySegment = countedCleanBySegment.filter { id, _ in
            guard let index = segmentIndexByID[id], segments.indices.contains(index) else { return false }
            return segments[index].end >= cutoff
        }
    }

    // MARK: Gaps + recovery

    private func openGap(at start: TimeInterval) {
        if recovery.gaps.contains(where: { !$0.filled && $0.end == nil }) { return }
        recovery.gaps.append(SessionRecovery.Gap(start: max(0, start)))
    }

    private func closeOpenGap(atOrBefore time: TimeInterval) {
        for index in recovery.gaps.indices where !recovery.gaps[index].filled && recovery.gaps[index].end == nil {
            if time > recovery.gaps[index].start {
                recovery.gaps[index].end = time
            }
        }
    }

    private func persistRecovery() {
        recovery.lastSettledEnd = lastSettledEnd
        recovery.duration = max(recovery.duration, elapsed)
        recovery.transcriptComplete = !recovery.gaps.contains(where: { !$0.filled })
        try? SessionRecoveryStore.save(recovery, in: deps.sessionDirectory(meta.id))
        lastRecoverySave = deps.clock.now()
    }

    // MARK: Ticker-adjacent meta saves

    private func saveMetaSoon() {
        let snapshot = meta
        let store = deps.store
        metaSaveTask?.cancel()
        metaSaveTask = Task { try? await store.save(snapshot) }
    }

    // MARK: Focus, rename, voices

    public func focus(on slot: Int?) {
        guard !isDiscarded else { return }
        meta.focusedSlot = slot
        updateSpeakerFocusStatus()
        saveMetaSoon()
    }

    public func rename(slot: Int, to name: String) {
        guard !isDiscarded else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = meta.speakers.firstIndex(where: { $0.slot == slot }) {
            meta.speakers[index].name = trimmed.isEmpty ? nil : trimmed
        } else {
            meta.speakers.append(SessionSpeaker(slot: slot, name: trimmed.isEmpty ? nil : trimmed))
            meta.speakers.sort { $0.slot < $1.slot }
        }
        saveMetaSoon()
    }

    public func answerSuggestion(accept: Bool) {
        guard let current = suggestion else { return }
        askedSlots.insert(current.slot)
        suggestion = nil
        guard accept, !isDiscarded else { return }
        if let index = meta.speakers.firstIndex(where: { $0.slot == current.slot }) {
            meta.speakers[index].voiceID = current.voice.id
            if meta.speakers[index].name == nil { meta.speakers[index].name = current.voice.name }
        } else {
            meta.speakers.append(SessionSpeaker(slot: current.slot, name: current.voice.name, voiceID: current.voice.id))
            meta.speakers.sort { $0.slot < $1.slot }
        }
        saveMetaSoon()
    }

    private func updateCleanCounting(_ segment: TranscriptSegment) {
        var perSlot: [Int: TimeInterval] = [:]
        for word in segment.words {
            if case .slot(let slot) = word.speaker {
                perSlot[slot, default: 0] += max(0, word.end - word.start)
            }
        }
        let previous = countedCleanBySegment[segment.id] ?? [:]
        for (slot, seconds) in perSlot {
            cleanSecondsBySlot[slot, default: 0] += seconds - (previous[slot] ?? 0)
        }
        for (slot, seconds) in previous where perSlot[slot] == nil {
            cleanSecondsBySlot[slot, default: 0] -= seconds
        }
        countedCleanBySegment[segment.id] = perSlot
    }

    private func cleanSamples(forSlot slot: Int) -> [Float] {
        var collected: [Float] = []
        let cap = AudioChunk.sampleRate * 5
        for segment in recentSegments {
            for word in segment.words where word.speaker == .slot(slot) {
                collected.append(contentsOf: ring.extract(from: word.start, to: word.end))
                if collected.count >= cap { return Array(collected.prefix(cap)) }
            }
        }
        return collected
    }

    private func maybeSuggestVoice() {
        guard deps.voiceMatching != nil, suggestion == nil, !voiceEmbeddingInFlight, !isDiscarded else { return }
        guard let slot = cleanSecondsBySlot.filter({ $0.value >= 3 }).keys.sorted().first(where: { candidate in
            !askedSlots.contains(candidate)
                && !attemptedSlots.contains(candidate)
                && !(meta.speakers.first(where: { $0.slot == candidate })?.voiceID != nil)
        }) else { return }
        attemptedSlots.insert(slot)
        let samples = cleanSamples(forSlot: slot)
        let needed = AudioChunk.sampleRate * 3
        guard samples.count >= needed, let matching = deps.voiceMatching else { return }
        voiceEmbeddingInFlight = true
        let store = deps.store
        voiceTask = Task { [weak self] in
            defer { Task { @MainActor in self?.voiceEmbeddingInFlight = false } }
            do {
                let embedding = try await matching.embedding(for: samples)
                let voices = (try? await store.voices()) ?? []
                guard let best = VoiceMatcher.bestMatch(embedding: embedding, among: voices) else { return }
                await MainActor.run { [weak self] in
                    guard let self, !self.isDiscarded, self.suggestion == nil, !self.askedSlots.contains(slot) else { return }
                    self.suggestion = VoiceSuggestion(slot: slot, voice: best)
                }
            } catch {
                // Voice matching is optional; stay silent and keep recording.
            }
        }
    }

    public func rememberVoice(slot: Int) async throws {
        guard let matching = deps.voiceMatching else {
            throw CoordinatorError.notEnoughCleanSpeech
        }
        let samples = cleanSamples(forSlot: slot)
        guard samples.count >= AudioChunk.sampleRate * 3 else {
            throw CoordinatorError.notEnoughCleanSpeech
        }
        let embedding = try await matching.embedding(for: samples)
        var voices = (try? await deps.store.voices()) ?? []
        let existingName = meta.speakers.first(where: { $0.slot == slot })?.displayName ?? "Speaker \(slot + 1)"
        let profile = VoiceProfile(name: existingName, embedding: embedding)
        voices.append(profile)
        try await deps.store.save(voices)
        if let index = meta.speakers.firstIndex(where: { $0.slot == slot }) {
            meta.speakers[index].voiceID = profile.id
        } else {
            meta.speakers.append(SessionSpeaker(slot: slot, voiceID: profile.id))
            meta.speakers.sort { $0.slot < $1.slot }
        }
        try? await deps.store.save(meta)
    }

    // MARK: Finish / discard

    /// Drains the engine, flushes every settled word, finalizes speaker
    /// labels, saves, and returns. Notes-final, media and sync continue in
    /// `SessionFinisher` via the `onFinished` hook.
    public func finish() async {
        guard !isFinished, !isDiscarded else { return }
        isFinished = true
        isFinishing = true
        status = .finishing
        level = 0
        partialText = ""
        restartTask?.cancel()
        voiceTask?.cancel()

        await capture?.stop()
        captureTask?.cancel()
        await captureTask?.value
        captureTask = nil

        if let engine = await box.engine {
            try? await engine.finish()
        }
        await speechEventTask?.value
        speechEventTask = nil
        _ = await box.setEngine(nil)

        if let tracker = await box.tracker {
            try? await tracker.finish()
        }
        await trackerEventTask?.value
        trackerEventTask = nil
        _ = await box.setTracker(nil)

        speechFeedTask?.cancel()
        trackerFeedTask?.cancel()
        await speechFeedTask?.value
        await trackerFeedTask?.value
        speechFeedTask = nil
        trackerFeedTask = nil

        let final = await pipeline.flushFinal()
        await handlePipelineOutput(final)
        await flushRelabels()

        // Wait for the writer to drain (bounded yields via the clock).
        var spins = 0
        while writerEnqueued > writerProcessed, spins < 100_000 {
            spins += 1
            await Task.yield()
            try? await deps.clock.sleep(0.01)
            if Task.isCancelled { break }
        }

        if writerFailed {
            try? await deps.store.append(segments, to: meta.id)
        }

        let heard = await pipeline.heardSecondsBySlot
        updateSpeakers(heard: heard)
        if let last = segments.last {
            meta.duration = max(elapsed, last.end)
        } else {
            meta.duration = elapsed
        }
        meta.phase = .needsNotes
        closeOpenGap(atOrBefore: meta.duration)
        persistRecovery()
        try? await deps.store.save(meta)

        tickerTask?.cancel()
        thermalTask?.cancel()
        notesWriterTask?.cancel()
        await tickerTask?.value
        await thermalTask?.value
        await notesWriterTask?.value
        notesStreamTask?.cancel()
        await notesStreamTask?.value
        speechState = .finished
        onFinished?(meta.id)
    }

    /// Stops everything first, waits for in-flight writes to settle, and only
    /// then deletes the folder, so a late write cannot resurrect it.
    public func discard() async {
        guard !isDiscarded else { return }
        isDiscarded = true
        isFinishing = false
        userPaused = false
        level = 0

        restartTask?.cancel()
        voiceTask?.cancel()
        tickerTask?.cancel()
        thermalTask?.cancel()
        captureTask?.cancel()
        speechEventTask?.cancel()
        trackerEventTask?.cancel()
        speechFeedTask?.cancel()
        trackerFeedTask?.cancel()
        notesStreamTask?.cancel()
        notesWriterTask?.cancel()
        writerTask?.cancel()
        metaSaveTask?.cancel()

        await capture?.stop()
        _ = await box.setEngine(nil)
        _ = await box.setTracker(nil)

        await captureTask?.value
        await speechEventTask?.value
        await trackerEventTask?.value
        await speechFeedTask?.value
        await trackerFeedTask?.value
        await notesStreamTask?.value
        await notesWriterTask?.value
        // The writer may be inside a store append that ignores cancellation;
        // awaiting it guarantees no write lands after the delete below.
        await writerTask?.value
        await tickerTask?.value
        await thermalTask?.value
        await restartTask?.value
        await voiceTask?.value
        await metaSaveTask?.value

        try? await deps.store.delete(meta.id)
    }
}
