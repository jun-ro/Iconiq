import Foundation
@testable import IconiqCore

// MARK: - Controllable clock (no real sleeps)

final class ManualClock: SessionClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private(set) var sleeps: [TimeInterval] = []

    init(start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        current = start
    }

    func now() -> Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func sleep(_ interval: TimeInterval) async throws {
        lock.lock()
        current = current.addingTimeInterval(max(0, interval))
        sleeps.append(interval)
        lock.unlock()
        if Task.isCancelled { throw CancellationError() }
        await Task.yield()
    }

    var recordedSleeps: [TimeInterval] {
        lock.lock(); defer { lock.unlock() }
        return sleeps
    }
}

// MARK: - Capture

final class FakeCapture: AudioCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<CaptureEvent, Error>.Continuation?
    private(set) var pauseCalls = 0
    private(set) var resumeCalls = 0
    private(set) var stopCalls = 0
    let safetyURL: URL

    init(safetyURL: URL) { self.safetyURL = safetyURL }

    func start() async throws -> AsyncThrowingStream<CaptureEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<CaptureEvent, Error>.makeStream(bufferingPolicy: .unbounded)
        lock.lock(); self.continuation = continuation; lock.unlock()
        return stream
    }

    func pause() async { lock.lock(); pauseCalls += 1; lock.unlock() }
    func resume() async throws { lock.lock(); resumeCalls += 1; lock.unlock() }
    func stop() async {
        lock.lock(); stopCalls += 1; let c = continuation; lock.unlock()
        c?.finish()
    }

    func emit(_ event: CaptureEvent) {
        lock.lock(); let c = continuation; lock.unlock()
        _ = c?.yield(event)
    }

    func emitChunk(start: TimeInterval, seconds: TimeInterval = 0.1, amplitude: Float = 0.5) {
        let count = Int(seconds * Double(AudioChunk.sampleRate))
        let chunk = AudioChunk(
            samples: Array(repeating: amplitude, count: count),
            startSample: Int64(start * Double(AudioChunk.sampleRate))
        )
        emit(.audio(chunk))
    }
}

final class CaptureFactory: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var captures: [FakeCapture] = []
    var count: Int { lock.lock(); defer { lock.unlock() }; return captures.count }
    func make(url: URL) -> any AudioCapturing {
        let capture = FakeCapture(safetyURL: url)
        lock.lock(); captures.append(capture); lock.unlock()
        return capture
    }
    func at(_ index: Int) -> FakeCapture {
        lock.lock(); defer { lock.unlock() }
        return captures[index]
    }
}

// MARK: - Speech engine

actor FakeEngine: SpeechEngine {
    let id: SpeechEngineID
    private let prepareError: (any Error)?
    private var continuation: AsyncThrowingStream<SpeechEvent, Error>.Continuation?
    private(set) var fedChunkCount = 0
    private(set) var fedSeconds: TimeInterval = 0
    private(set) var finishCalls = 0
    private(set) var fedAfterFinish = 0
    private(set) var prepareCalls = 0
    var finalWords: [TranscriptWord] = []
    /// When set, `finish` returns one word per fed chunk.
    private var echoesChunks = false
    private var echoed: [TranscriptWord] = []
    private var prepareGateOpen = true
    private var prepareWaiters: [CheckedContinuation<Void, Never>] = []

    func echoChunks() { echoesChunks = true }
    func closePrepareGate() { prepareGateOpen = false }
    func releasePrepareGate() {
        prepareGateOpen = true
        let waiters = prepareWaiters
        prepareWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    init(id: SpeechEngineID, prepareError: (any Error)? = nil) {
        self.id = id
        self.prepareError = prepareError
    }

    func prepare() async throws {
        prepareCalls += 1
        if !prepareGateOpen {
            await withCheckedContinuation { prepareWaiters.append($0) }
        }
        if let prepareError { throw prepareError }
        if Task.isCancelled { throw CancellationError() }
    }

    func start(locale: Locale) async throws -> AsyncThrowingStream<SpeechEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<SpeechEvent, Error>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        return stream
    }

    func feed(_ chunk: AudioChunk) async throws {
        if finishCalls > 0 { fedAfterFinish += 1 }
        fedChunkCount += 1
        fedSeconds += chunk.duration
        if echoesChunks {
            echoed.append(TranscriptWord(
                text: "w\(fedChunkCount)", start: chunk.startTime, end: chunk.startTime + chunk.duration, speaker: .pending
            ))
        }
    }

    func finish() async throws {
        finishCalls += 1
        if !echoed.isEmpty { continuation?.yield(.words(echoed)) }
        if !finalWords.isEmpty { continuation?.yield(.words(finalWords)) }
        continuation?.finish()
        continuation = nil
    }

    func emitWords(_ words: [TranscriptWord]) {
        _ = continuation?.yield(.words(words))
    }

    func emitPartial(_ text: String) {
        _ = continuation?.yield(.partial(text))
    }

    func failMidStream(_ error: Error) {
        continuation?.finish(throwing: error)
        continuation = nil
    }
}

final class EngineFactory: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var engines: [FakeEngine] = []
    private(set) var requestedIDs: [SpeechEngineID] = []
    var prepareError: (any Error)?
    var prepareErrorByIndex: [Int: any Error] = [:]
    /// Used instead of a new engine for the first request.
    var firstEngine: FakeEngine?

    var count: Int { lock.lock(); defer { lock.unlock() }; return engines.count }

    func make(id: SpeechEngineID) -> any SpeechEngine {
        lock.lock()
        let index = engines.count
        let error = prepareErrorByIndex[index] ?? prepareError
        let engine = index == 0 && firstEngine != nil ? firstEngine! : FakeEngine(id: id, prepareError: error)
        engines.append(engine)
        requestedIDs.append(id)
        lock.unlock()
        return engine
    }

    func at(_ index: Int) -> FakeEngine {
        lock.lock(); defer { lock.unlock() }
        return engines[index]
    }
}

// MARK: - Speaker tracker

actor FakeTracker: SpeakerTracking {
    private var continuation: AsyncThrowingStream<SpeakerFrames, Error>.Continuation?
    private(set) var fedChunkCount = 0
    private var gateOpen = true
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var finishCalls = 0

    func prepare() async throws {}

    func start() async throws -> AsyncThrowingStream<SpeakerFrames, Error> {
        let (stream, continuation) = AsyncThrowingStream<SpeakerFrames, Error>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        return stream
    }

    func feed(_ chunk: AudioChunk) async throws {
        fedChunkCount += 1
        if !gateOpen {
            await withCheckedContinuation { gateWaiters.append($0) }
        }
        if Task.isCancelled { throw CancellationError() }
    }

    func closeGate() { gateOpen = false }

    func releaseGate() {
        gateOpen = true
        let waiters = gateWaiters
        gateWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    func finish() async throws {
        finishCalls += 1
        continuation?.finish()
        continuation = nil
    }

    func emitFrames(_ frames: SpeakerFrames) {
        _ = continuation?.yield(frames)
    }
}

final class TrackerFactory: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var trackers: [FakeTracker] = []
    var returnNil = false
    var startGated = false

    var count: Int { lock.lock(); defer { lock.unlock() }; return trackers.count }

    func make() -> (any SpeakerTracking)? {
        lock.lock(); defer { lock.unlock() }
        if returnNil { return nil }
        let tracker = FakeTracker()
        trackers.append(tracker)
        return tracker
    }

    func at(_ index: Int) -> FakeTracker {
        lock.lock(); defer { lock.unlock() }
        return trackers[index]
    }
}

// MARK: - Notes / provider / llm fake

actor FakeNotes: NotesWriting {
    var statusToEmit: NotesStatus = .idle
    var finalizeError: (any Error)?
    var finalizedTitle = "Cells"
    private(set) var addedSegmentIDs: [Int] = []
    private(set) var finalizeCalls = 0
    private(set) var latestSpeaker: [Int: SpeakerLabel] = [:]
    private var stream: AsyncStream<NotesEvent>.Continuation?
    private var gateOpen = true

    var hasStarted: Bool { stream != nil }
    func emit(_ event: NotesEvent) { stream?.yield(event) }
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []

    func setFinalizeError(_ error: (any Error)?) { finalizeError = error }
    func closeGate() { gateOpen = false }
    func releaseGate() {
        gateOpen = true
        let waiters = gateWaiters; gateWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    func start(session: UUID, notes: LectureNotes?) async -> AsyncStream<NotesEvent> {
        let (stream, continuation) = AsyncStream<NotesEvent>.makeStream(bufferingPolicy: .unbounded)
        continuation.yield(.status(statusToEmit))
        self.stream = continuation
        return stream
    }

    func add(_ segments: [TranscriptSegment], focusedSlot: Int?) async {
        addedSegmentIDs.append(contentsOf: segments.map(\.id))
        for segment in segments { latestSpeaker[segment.id] = segment.words.first?.speaker }
    }

    func finalize(session: UUID, transcript: [TranscriptSegment], focusedSlot: Int?) async throws -> LectureNotes {
        finalizeCalls += 1
        if !gateOpen {
            await withCheckedContinuation { gateWaiters.append($0) }
        }
        if Task.isCancelled { throw CancellationError() }
        if let finalizeError { throw finalizeError }
        return LectureNotes(
            title: finalizedTitle,
            revision: 1,
            sections: [NoteSection(id: "s1", title: "Intro", bullets: [
                NoteBullet(id: "b1", text: "A note.", sources: transcript.first.map { [$0.id] } ?? []),
            ])],
            coveredThrough: transcript.last?.id ?? -1
        )
    }
}

actor FakeProvider: ProviderConfiguring {
    var hasKeyValue: Bool
    init(hasKey: Bool = true) { hasKeyValue = hasKey }
    func settings() async -> ProviderSettings? {
        ProviderSettings(preset: .custom, baseURL: URL(string: "https://example.com/v1")!, model: "m")
    }
    func hasKey() async -> Bool { hasKeyValue }
    func save(_ settings: ProviderSettings, key: String?) async throws {}
    func removeKey() async throws {}
}

actor FakeLLM: LLMCompleting {
    func complete(_ request: LLMRequest) async throws -> String { "{}" }
    func models() async throws -> [LLMModel] { [] }
}

actor FakeModels: ModelManaging {
    func state(of model: ModelID) async -> ModelState { .installed }
    func updates(for model: ModelID) async -> AsyncStream<ModelState> {
        let (stream, continuation) = AsyncStream<ModelState>.makeStream()
        continuation.yield(.installed)
        continuation.finish()
        return stream
    }
    func install(_ model: ModelID, allowCellular: Bool) async {}
    func cancel(_ model: ModelID) async {}
    func remove(_ model: ModelID) async throws {}
}

// MARK: - Sync / media

actor FakeSync: SyncManaging {
    private(set) var syncNowCalls = 0
    private var allSynced = false
    func settings() async -> SyncSettings { SyncSettings() }
    func save(_ settings: SyncSettings, password: String?) async throws {}
    func connectGoogleDrive() async throws {}
    func disconnect() async throws {}
    func test() async throws {}
    func syncNow() async {
        syncNowCalls += 1
        allSynced = true
    }
    func statuses() async -> AsyncStream<SyncStatus> {
        let (stream, continuation) = AsyncStream<SyncStatus>.makeStream()
        continuation.yield(.idle(lastSync: nil))
        return stream
    }
    func isSynced(_ session: UUID) async -> Bool { allSynced }
}

actor FakeMedia: MediaProducing {
    var stage: MediaStage = .finished(MediaResult(
        videoFileName: "video.mp4", videoDuration: 12,
        stills: [MediaResult.Still(id: "sc1", fileName: "sc1.png", altText: "First scene.")]
    ))
    private var held: AsyncStream<MediaStage>.Continuation?
    private var holdNext = false
    func holdNextVideo() { holdNext = true }
    private(set) var produceCalls = 0
    private(set) var cancelledIDs: [UUID] = []

    func produce(session: UUID) async -> AsyncStream<MediaStage> {
        produceCalls += 1
        let stage = self.stage
        let (stream, continuation) = AsyncStream<MediaStage>.makeStream(bufferingPolicy: .unbounded)
        if holdNext {
            holdNext = false
            held = continuation
            continuation.yield(.planning)
            return stream
        }
        continuation.yield(stage)
        continuation.finish()
        return stream
    }
    func cancel(session: UUID) async {
        cancelledIDs.append(session)
        held?.yield(.paused)
        held?.finish()
        held = nil
    }
}

// MARK: - Voice / cleaner

actor FakeVoiceMatching: VoiceMatching {
    var embeddingToReturn: [Float] = [1, 0]
    private(set) var calls: [[Float]] = []
    func prepare() async throws {}
    func embedding(for samples: [Float]) async throws -> [Float] {
        calls.append(samples)
        return embeddingToReturn
    }
}

actor FakeCleaner: SpeechCleaning {
    var hidden: Set<Int> = [0]
    func prepare() async throws {}
    func hiddenWords(in segment: TranscriptSegment, engine: SpeechEngineID) async throws -> Set<Int> {
        hidden
    }
}

// MARK: - Thermal

final class ThermalFake: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [AsyncStream<ProcessInfo.ThermalState>.Continuation] = []

    func stream() -> AsyncStream<ProcessInfo.ThermalState> {
        let (stream, continuation) = AsyncStream<ProcessInfo.ThermalState>.makeStream(bufferingPolicy: .unbounded)
        lock.lock(); continuations.append(continuation); lock.unlock()
        return stream
    }

    func send(_ state: ProcessInfo.ThermalState) {
        lock.lock(); let all = continuations; lock.unlock()
        for continuation in all { continuation.yield(state) }
    }
}

// MARK: - File transcriber

final class TranscriberFake: @unchecked Sendable {
    private let lock = NSLock()
    var script: [TranscriptWord] = []
    var error: (any Error)?
    private(set) var calls: [(url: URL, start: TimeInterval, engine: SpeechEngineID)] = []

    func transcribe(url: URL, startTime: TimeInterval, endTime: TimeInterval?, engine: SpeechEngineID) -> AsyncThrowingStream<SpeechEvent, Error> {
        lock.lock()
        calls.append((url, startTime, engine))
        let words = script
            .filter { $0.start >= startTime - 0.001 && $0.start < (endTime ?? .infinity) }
            .sorted { $0.start < $1.start }
        let failure = error
        lock.unlock()
        let (stream, continuation) = AsyncThrowingStream<SpeechEvent, Error>.makeStream(bufferingPolicy: .unbounded)
        if let failure {
            continuation.finish(throwing: failure)
            return stream
        }
        if !words.isEmpty { continuation.yield(.words(words)) }
        continuation.finish()
        return stream
    }
}

// MARK: - In-memory store (for the long-session test)

actor MemoryStore: SessionStoring {
    private var metas: [UUID: SessionMeta] = [:]
    private var transcripts: [UUID: [Int: TranscriptSegment]] = [:]
    private var notesByID: [UUID: LectureNotes] = [:]
    private var plans: [UUID: ScenePlan] = [:]
    private var voiceList: [VoiceProfile] = []
    let root: URL

    init(root: URL) { self.root = root }

    func list() async throws -> [SessionMeta] {
        metas.values.sorted { $0.createdAt > $1.createdAt }
    }
    func load(_ id: UUID) async throws -> SessionMeta {
        guard let meta = metas[id] else { throw FileSessionStoreError.sessionNotFound(id) }
        return meta
    }
    func save(_ meta: SessionMeta) async throws { metas[meta.id] = meta }
    func delete(_ id: UUID) async throws {
        metas[id] = nil; transcripts[id] = nil; notesByID[id] = nil; plans[id] = nil
    }
    func append(_ segments: [TranscriptSegment], to id: UUID) async throws {
        var dict = transcripts[id] ?? [:]
        for segment in segments { dict[segment.id] = segment }
        transcripts[id] = dict
    }
    func transcript(_ id: UUID) async throws -> [TranscriptSegment] {
        (transcripts[id]?.values.sorted { $0.id < $1.id }) ?? []
    }
    func notes(_ id: UUID) async throws -> LectureNotes? { notesByID[id] }
    func save(_ notes: LectureNotes, for id: UUID) async throws { notesByID[id] = notes }
    func plan(_ id: UUID) async throws -> ScenePlan? { plans[id] }
    func save(_ plan: ScenePlan, for id: UUID) async throws { plans[id] = plan }
    func mediaDirectory(_ id: UUID) async throws -> URL {
        root.appendingPathComponent("\(id.uuidString)/media", isDirectory: true)
    }
    func voices() async throws -> [VoiceProfile] { voiceList }
    func save(_ voices: [VoiceProfile]) async throws { voiceList = voices }
}
