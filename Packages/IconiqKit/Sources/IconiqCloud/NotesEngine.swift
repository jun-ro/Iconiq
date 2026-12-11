import Foundation
import IconiqCore
import Network

/// Clock for `NotesEngine`, injected so tests can run in virtual time.
public protocol NotesClock: Sendable {
    func now() -> Date
    func sleep(_ seconds: TimeInterval) async throws
}

public struct SystemNotesClock: NotesClock {
    public init() {}
    public func now() -> Date { Date() }
    public func sleep(_ seconds: TimeInterval) async throws {
        guard seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

/// Connectivity reports for `NotesEngine`. `PathNetworkMonitor` is the
/// real `NWPathMonitor`-backed implementation; tests use a fake.
public protocol NetworkMonitoring: Sendable {
    func start(onChange: @escaping @Sendable (Bool) -> Void)
    func stop()
}

public final class PathNetworkMonitor: @unchecked Sendable, NetworkMonitoring {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "iconiq.network-monitor")
    private let lock = NSLock()
    private var started = false

    public init() {}

    public func start(onChange: @escaping @Sendable (Bool) -> Void) {
        let shouldStart = lock.withLock { () -> Bool in
            if started { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        monitor.pathUpdateHandler = { path in
            onChange(path.status == .satisfied)
        }
        monitor.start(queue: queue)
    }

    public func stop() {
        monitor.cancel()
    }
}

public struct NotesEngineConfig: Sendable {
    /// Live pass needs at least this many new words (of the focused
    /// speaker, when one is focused).
    public var minNewWords: Int
    /// And at least this many seconds since the last successful pass.
    public var minIntervalSeconds: TimeInterval
    /// Prompt budget for one live delta, in characters of transcript lines.
    public var liveMaxDeltaCharacters: Int
    /// Prompt budget for one finalize chunk, in characters of lines.
    public var finalizeChunkCharacters: Int
    /// Attempts per finalize chunk before giving up and throwing.
    public var maxFinalizeAttempts: Int
    public var backoffBaseSeconds: TimeInterval
    public var backoffCapSeconds: TimeInterval
    /// Wait between finalize attempts, times the attempt number. Short,
    /// because the user is watching the session finish.
    public var finalizeBackoffSeconds: TimeInterval
    /// A longer `Retry-After` than this ends finalize with an error the user
    /// can act on, instead of a silent wait.
    public var maxFinalizeWaitSeconds: TimeInterval
    /// Reasoning models spend part of this before they write the patch.
    public var maxOutputTokens: Int
    public var finalizeMaxOutputTokens: Int

    public init(
        minNewWords: Int = 40,
        minIntervalSeconds: TimeInterval = 120,
        liveMaxDeltaCharacters: Int = 3_600,
        finalizeChunkCharacters: Int = 8_000,
        maxFinalizeAttempts: Int = 3,
        backoffBaseSeconds: TimeInterval = 60,
        backoffCapSeconds: TimeInterval = 300,
        finalizeBackoffSeconds: TimeInterval = 5,
        maxFinalizeWaitSeconds: TimeInterval = 60,
        maxOutputTokens: Int = 4_096,
        finalizeMaxOutputTokens: Int = 8_192
    ) {
        self.minNewWords = minNewWords
        self.minIntervalSeconds = minIntervalSeconds
        self.liveMaxDeltaCharacters = liveMaxDeltaCharacters
        self.finalizeChunkCharacters = finalizeChunkCharacters
        self.maxFinalizeAttempts = maxFinalizeAttempts
        self.backoffBaseSeconds = backoffBaseSeconds
        self.backoffCapSeconds = backoffCapSeconds
        self.finalizeBackoffSeconds = finalizeBackoffSeconds
        self.maxFinalizeWaitSeconds = maxFinalizeWaitSeconds
        self.maxOutputTokens = maxOutputTokens
        self.finalizeMaxOutputTokens = finalizeMaxOutputTokens
    }
}

/// Live notes engine: the `NotesWriting` implementation.
///
/// Rules (from `docs/ARCHITECTURE.md`): a live pass runs when there are at
/// least `minNewWords` new settled words *and* `minIntervalSeconds` have
/// passed since the last successful pass; one request in flight; only the
/// new delta plus compact note state is sent; invalid patches change
/// nothing and do not advance the watermark; with a focused speaker only
/// that speaker's words are sent (the focus is read per `add` call, so
/// changing focus mid-session takes effect on the next pass, and a pass
/// already in flight keeps the focus it started with); backoff is
/// `backoffBaseSeconds` times consecutive failures capped at
/// `backoffCapSeconds`, honouring `Retry-After`; a 401 stops live passes
/// (`halted`) until `start` or `providerChanged` is called; offline failures report
/// `waitingForNetwork`, and a `NetworkMonitoring` reconnect retries at
/// once. Segments arriving during a request stay buffered: a pass only
/// covers the snapshot it sent. A provider refusal counts its delta as
/// read (the final pass re-reads everything, so nothing is lost for
/// good) so one refused passage cannot wedge the lecture.
///
/// `finalize` re-reads the whole transcript in chunks that fit the
/// prompt budget, applying each chunk's patch to the accumulated notes —
/// that sequential application is the merge — retrying transient
/// failures a few times per chunk and keeping source ids exact.
public actor NotesEngine: NotesWriting {
    private let llm: any LLMCompleting
    private let provider: (any ProviderConfiguring)?
    private let clock: any NotesClock
    private let network: (any NetworkMonitoring)?
    private let config: NotesEngineConfig

    private var sessionID: UUID?
    private var notes = LectureNotes()
    private var continuation: AsyncStream<NotesEvent>.Continuation?
    private var segmentsByID: [Int: TranscriptSegment] = [:]
    private var focusedSlot: Int?
    private var started = false
    private var lastPassAt: Date?
    private var consecutiveFailures = 0
    private var nextAttemptAt: Date?
    private var halted = false
    private var isRunning = false
    private var finalizeCount = 0
    private var isFinalizing: Bool { finalizeCount > 0 }
    private var liveTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private var wakeAt: Date?
    private var wakeToken = 0
    private var lastFailureWasOffline = false
    private var connected = true
    private var monitorStarted = false

    public init(
        llm: any LLMCompleting,
        provider: (any ProviderConfiguring)? = nil,
        clock: any NotesClock = SystemNotesClock(),
        network: (any NetworkMonitoring)? = nil,
        config: NotesEngineConfig = NotesEngineConfig()
    ) {
        self.llm = llm
        self.provider = provider
        self.clock = clock
        self.network = network
        self.config = config
    }

    // MARK: - NotesWriting

    public func start(session: UUID, notes: LectureNotes?) async -> AsyncStream<NotesEvent> {
        // A pass for the previous session must not write into this one.
        if let task = liveTask {
            task.cancel()
            await task.value
        }
        cancelWake()
        continuation?.finish()
        let (stream, newContinuation) = AsyncStream<NotesEvent>.makeStream(bufferingPolicy: .unbounded)
        continuation = newContinuation

        sessionID = session
        self.notes = notes ?? LectureNotes()
        segmentsByID = [:]
        focusedSlot = nil
        lastPassAt = nil
        consecutiveFailures = 0
        nextAttemptAt = nil
        lastFailureWasOffline = false
        halted = false
        started = true

        if let network, !monitorStarted {
            monitorStarted = true
            network.start { [weak self] isConnected in
                Task { await self?.networkChanged(isConnected) }
            }
        }

        if let provider, await provider.hasKey() == false {
            emit(.status(.off))
            emit(.notes(self.notes))
        } else {
            emit(.notes(self.notes))
            emit(.status(.idle))
        }
        return stream
    }

    public func add(_ segments: [TranscriptSegment], focusedSlot: Int?) async {
        for segment in segments {
            segmentsByID[segment.id] = segment
        }
        self.focusedSlot = focusedSlot
        guard started else { return }
        ensureLiveDrive()
    }

    /// Call after the user saves a new key, model or provider, so live notes
    /// resume without restarting the session.
    public func providerChanged() {
        halted = false
        consecutiveFailures = 0
        nextAttemptAt = nil
        guard started else { return }
        emit(.status(.idle))
        ensureLiveDrive()
    }

    public func finalize(session: UUID, transcript: [TranscriptSegment], focusedSlot: Int?) async throws -> LectureNotes {
        finalizeCount += 1
        defer {
            finalizeCount -= 1
            // Another session may have waited for this one.
            if sessionID != session { ensureLiveDrive() }
        }
        if let task = liveTask {
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        }
        try Task.checkCancellation()

        if sessionID == nil { sessionID = session }
        if sessionID == session {
            cancelWake()
            self.focusedSlot = focusedSlot
        }

        // Deduplicate by id (last wins), then put in spoken order. Recovered
        // text has a later id than the live text that follows it.
        var byID: [Int: TranscriptSegment] = [:]
        for segment in transcript { byID[segment.id] = segment }
        let ordered = byID.values.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        var current = sessionID == session ? notes : LectureNotes()
        guard !ordered.isEmpty else { return current }
        if sessionID == session {
            for segment in ordered { segmentsByID[segment.id] = segment }
        }

        let chunks = Self.chunks(ordered, focusedSlot: focusedSlot, maxCharacters: config.finalizeChunkCharacters)
        for chunk in chunks {
            current = try await finalizeChunk(chunk, notes: current, session: session)
            // A new session may have started while this one was finishing.
            if sessionID == session {
                notes = current
                emit(.notes(current))
            }
        }
        if let maxID = ordered.map(\.id).max(), maxID > current.coveredThrough {
            current.coveredThrough = maxID
        }
        if sessionID == session {
            notes = current
            lastPassAt = clock.now()
            halted = false
            emit(.status(.idle))
        }
        return current
    }

    // MARK: - Live passes

    private func ensureLiveDrive() {
        guard started, !halted, !isFinalizing, liveTask == nil, !isRunning else { return }
        guard eligible(at: clock.now()) else {
            scheduleWakeIfNeeded()
            return
        }
        liveTask = Task { await self.driveLoop() }
    }

    private func driveLoop() async {
        guard !isRunning else { return }
        isRunning = true
        var shouldContinue = true
        while shouldContinue, !Task.isCancelled {
            guard eligible(at: clock.now()) else { break }
            shouldContinue = await performLivePass()
        }
        isRunning = false
        liveTask = nil
        scheduleWakeIfNeeded()
    }

    /// Returns true when the loop may immediately re-check eligibility
    /// (success or refusal-advance), false when it should stop and wait.
    private func performLivePass() async -> Bool {
        guard let snapshot = pendingSnapshot() else { return false }
        let focus = focusedSlot
        let items = Self.deltaItems(snapshot.segments, focusedSlot: focus)
        let (sentItems, skippedEarlier) = Self.newestFitting(
            items, maxCharacters: config.liveMaxDeltaCharacters
        )
        guard !sentItems.isEmpty else { return false }

        emit(.status(.updating))
        let request = LLMRequest(
            system: NotesPrompts.system,
            user: NotesPrompts.userPrompt(
                notes: notes, deltaLines: sentItems.map(\.line),
                skippedEarlier: skippedEarlier, isFinalPass: false
            ),
            jsonSchema: NotesPrompts.patchJSONSchema,
            maxOutputTokens: config.maxOutputTokens,
            temperature: 0.2,
            sessionID: sessionID?.uuidString ?? "iconiq-notes"
        )
        do {
            let reply = try await llm.complete(request)
            let patch = try NotesPrompts.decodePatch(reply)
            let applied = try NotePatchApplier.apply(
                patch, to: notes,
                validSourceIDs: Set(sentItems.map(\.segmentID)),
                coveredThrough: snapshot.maxID
            )
            try Task.checkCancellation()
            notes = applied
            lastPassAt = clock.now()
            consecutiveFailures = 0
            lastFailureWasOffline = false
            nextAttemptAt = nil
            emit(.notes(notes))
            emit(.status(.idle))
            return true
        } catch is CancellationError {
            emit(.status(.idle))
            return false
        } catch let error as LLMError {
            return handleFailure(error, snapshotMaxID: snapshot.maxID)
        } catch {
            // Invalid patch (NotePatchError) or anything else: the
            // watermark stays put and we back off.
            return handleFailure(.invalidResponse, snapshotMaxID: snapshot.maxID)
        }
    }

    /// Handles a failed pass. True means "loop may re-check eligibility".
    private func handleFailure(_ error: LLMError, snapshotMaxID: Int) -> Bool {
        let now = clock.now()
        lastFailureWasOffline = error == .offline
        switch error {
        case .unauthorized:
            halted = true
            consecutiveFailures = 0
            nextAttemptAt = nil
            emit(.status(.failed(.unauthorized)))
            return false
        case .notConfigured:
            nextAttemptAt = nil
            emit(.status(.off))
            return false
        case .refused(let message):
            // Count the delta as read so one refused passage cannot wedge
            // the lecture; the final pass re-reads the full transcript.
            if snapshotMaxID > notes.coveredThrough {
                notes.coveredThrough = snapshotMaxID
            }
            lastPassAt = now
            consecutiveFailures = 0
            nextAttemptAt = nil
            emit(.notes(notes))
            emit(.status(.failed(.refused(message))))
            return true
        case .rateLimited(let retryAfter):
            consecutiveFailures += 1
            let delay = retryAfter ?? backoff()
            nextAttemptAt = now.addingTimeInterval(delay)
            emit(.status(.retrying(at: nextAttemptAt ?? now)))
            return false
        case .offline:
            consecutiveFailures += 1
            nextAttemptAt = now.addingTimeInterval(backoff())
            emit(.status(.waitingForNetwork))
            return false
        case .server, .truncated, .invalidResponse:
            consecutiveFailures += 1
            nextAttemptAt = now.addingTimeInterval(backoff())
            emit(.status(.retrying(at: nextAttemptAt ?? now)))
            return false
        }
    }

    // MARK: - Finalize chunks

    private struct ChunkItem: Sendable {
        var segmentID: Int
        var line: String
    }

    private func finalizeChunk(
        _ chunk: [(segment: TranscriptSegment, text: String)],
        notes: LectureNotes,
        session: UUID
    ) async throws -> LectureNotes {
        var current = notes
        let sentItems = chunk
            .filter { !$0.text.isEmpty }
            .map { ChunkItem(segmentID: $0.segment.id, line: NotesPrompts.line(segmentID: $0.segment.id, seconds: $0.segment.start, text: $0.text)) }
        guard let chunkMaxID = chunk.map(\.segment.id).max() else { return current }
        guard !sentItems.isEmpty else {
            current.coveredThrough = max(current.coveredThrough, chunkMaxID)
            return current
        }
        let boundedItems = sentItems.map { item -> ChunkItem in
            ChunkItem(segmentID: item.segmentID, line: String(item.line.prefix(config.finalizeChunkCharacters)))
        }

        var attempt = 0
        var rejection: String?
        while true {
            attempt += 1
            try Task.checkCancellation()
            do {
                let request = LLMRequest(
                    system: NotesPrompts.system,
                    user: NotesPrompts.userPrompt(
                        notes: current, deltaLines: boundedItems.map(\.line),
                        skippedEarlier: false, isFinalPass: true,
                        rejection: rejection
                    ),
                    jsonSchema: NotesPrompts.patchJSONSchema,
                    maxOutputTokens: config.finalizeMaxOutputTokens,
                    temperature: 0.2,
                    sessionID: session.uuidString
                )
                let reply = try await llm.complete(request)
                let patch = try NotesPrompts.decodePatch(reply)
                let applied = try NotePatchApplier.apply(
                    patch, to: current,
                    validSourceIDs: Set(boundedItems.map(\.segmentID)),
                    coveredThrough: chunkMaxID
                )
                try Task.checkCancellation()
                return applied
            } catch let error as LLMError {
                let transient: Bool
                var delay: TimeInterval?
                switch error {
                case .offline, .server, .truncated, .invalidResponse:
                    transient = true
                case .rateLimited(let retryAfter):
                    transient = true
                    delay = retryAfter
                case .unauthorized, .refused, .notConfigured:
                    transient = false
                }
                guard transient, attempt < config.maxFinalizeAttempts else { throw error }
                let wait = delay ?? config.finalizeBackoffSeconds * Double(attempt)
                guard wait <= config.maxFinalizeWaitSeconds else { throw error }
                try await clock.sleep(wait)
            } catch let error as NotePatchError {
                guard attempt < config.maxFinalizeAttempts else { throw LLMError.invalidResponse }
                rejection = String(describing: error)
            }
        }
    }

    // MARK: - Wake-ups and network

    /// Sleeps until time is the only thing left to wait for. When something
    /// else blocks the next pass (network, key, too few words), the event
    /// that clears it calls `ensureLiveDrive`, so no timer is needed.
    private func scheduleWakeIfNeeded() {
        guard started, !halted, !isFinalizing, connected, hasEnoughWords() else { return }
        let intervalEnd = lastPassAt?.addingTimeInterval(config.minIntervalSeconds)
        guard let at = [nextAttemptAt, intervalEnd].compactMap({ $0 }).max() else { return }
        let delay = at.timeIntervalSince(clock.now())
        guard delay > 0 else { return }
        if let wakeAt, wakeAt <= at { return }

        cancelWake()
        wakeAt = at
        let token = wakeToken
        let clock = self.clock
        wakeTask = Task { [weak self] in
            do { try await clock.sleep(delay) } catch { return }
            await self?.wakeUp(token)
        }
    }

    private func cancelWake() {
        wakeTask?.cancel()
        wakeTask = nil
        wakeAt = nil
        wakeToken += 1
    }

    private func wakeUp(_ token: Int) {
        guard token == wakeToken else { return }
        wakeTask = nil
        wakeAt = nil
        ensureLiveDrive()
    }

    private func networkChanged(_ isConnected: Bool) {
        let wasConnected = connected
        connected = isConnected
        guard started else { return }
        if isConnected {
            // The monitor also reports changes between working networks.
            // Those must not cancel a rate-limit wait.
            guard !wasConnected || lastFailureWasOffline else { return }
            if lastFailureWasOffline { nextAttemptAt = nil }
            lastFailureWasOffline = false
            if !halted, liveTask == nil { emit(.status(.idle)) }
            ensureLiveDrive()
        } else if !halted {
            emit(.status(.waitingForNetwork))
        }
    }

    // MARK: - Snapshot helpers

    private func pendingSnapshot() -> (segments: [TranscriptSegment], maxID: Int)? {
        let pending = segmentsByID.values
            .filter { $0.id > notes.coveredThrough }
            .sorted { $0.id < $1.id }
        guard let maxID = pending.map(\.id).max() else { return nil }
        return (pending, maxID)
    }

    private func eligible(at now: Date) -> Bool {
        guard started, !halted, !isFinalizing, connected else { return false }
        if let nextAttemptAt, now < nextAttemptAt { return false }
        if let lastPassAt, now.timeIntervalSince(lastPassAt) < config.minIntervalSeconds { return false }
        return hasEnoughWords()
    }

    private func hasEnoughWords() -> Bool {
        guard let snapshot = pendingSnapshot() else { return false }
        let words = Self.wordCount(snapshot.segments, focusedSlot: focusedSlot)
        return words >= config.minNewWords
    }

    private func backoff() -> TimeInterval {
        backoff(failures: max(1, consecutiveFailures))
    }

    private func backoff(failures: Int) -> TimeInterval {
        min(config.backoffCapSeconds, config.backoffBaseSeconds * Double(max(1, failures)))
    }

    private func emit(_ event: NotesEvent) {
        continuation?.yield(event)
    }

    // MARK: - Pure helpers (internal for tests)

    struct DeltaItem: Sendable {
        var segmentID: Int
        var line: String
    }

    static func wordCount(_ segments: [TranscriptSegment], focusedSlot: Int?) -> Int {
        segments.reduce(0) { total, segment in
            total + segment.text(focusedOn: focusedSlot)
                .split(whereSeparator: { $0.isWhitespace }).count
        }
    }

    static func deltaItems(_ segments: [TranscriptSegment], focusedSlot: Int?) -> [DeltaItem] {
        segments.compactMap { segment in
            let text = segment.text(focusedOn: focusedSlot)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return DeltaItem(
                segmentID: segment.id,
                line: NotesPrompts.line(segmentID: segment.id, seconds: segment.start, text: text)
            )
        }
    }

    /// Newest items fitting the character budget, in ascending order.
    /// `skippedEarlier` is true when older items were left out.
    static func newestFitting(_ items: [DeltaItem], maxCharacters: Int) -> (items: [DeltaItem], skippedEarlier: Bool) {
        var total = 0
        var picked: [DeltaItem] = []
        for item in items.reversed() {
            if picked.isEmpty {
                if item.line.count <= maxCharacters {
                    picked.append(item)
                    total += item.line.count
                } else {
                    // One oversized newest segment: truncate its line.
                    let truncated = String(item.line.prefix(maxCharacters))
                    picked.append(DeltaItem(segmentID: item.segmentID, line: truncated))
                    total += truncated.count
                    break
                }
            } else if total + item.line.count <= maxCharacters {
                picked.append(item)
                total += item.line.count
            } else {
                break
            }
        }
        let skipped = picked.count < items.count
        return (Array(picked.reversed()), skipped)
    }

    static func chunks(
        _ segments: [TranscriptSegment],
        focusedSlot: Int?,
        maxCharacters: Int
    ) -> [[(segment: TranscriptSegment, text: String)]] {
        var result: [[(segment: TranscriptSegment, text: String)]] = []
        var current: [(segment: TranscriptSegment, text: String)] = []
        var currentLength = 0
        for segment in segments {
            let text = segment.text(focusedOn: focusedSlot)
            let lineLength = NotesPrompts.line(segmentID: segment.id, seconds: segment.start, text: text).count
            if !current.isEmpty, currentLength + lineLength > maxCharacters {
                result.append(current)
                current = []
                currentLength = 0
            }
            current.append((segment, text))
            currentLength += lineLength
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
