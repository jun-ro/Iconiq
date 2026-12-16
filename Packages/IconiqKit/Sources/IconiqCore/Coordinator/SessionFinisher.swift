import Foundation

public enum LessonActivity: Equatable, Sendable {
    case notes
    case planning
    case video(completed: Int, total: Int)
}

/// Something about a finished session changed while its screen may be open.
public enum SessionChange: Sendable {
    case media(MediaStage)
    /// Transcript, notes or details were saved. Read them again.
    case saved
}

/// Continues a session after Finish, and again at app launch, from whatever
/// phase it reached. Every step is idempotent and persisted before the next
/// begins, so an app kill at any point resumes cleanly:
///
/// 1. Fill missing transcript gaps from the safety audio (`recovery.json`
///    records them; re-running de-duplicates by time and text).
/// 2. Delete the safety audio only after every gap is filled and saved, and
///    only when `keepAudio` is off.
/// 3. Final notes pass (`.needsNotes` while there is no key or on failure,
///    including 401; the transcript stays fully usable).
/// 4. Media when `autoMakeMedia` is on (or when forced by the detail screen).
/// 5. Sync.
///
/// Segment ids never change here: notes and media cite them. Recovered text
/// gets new ids and the store returns segments in spoken order.
public actor SessionFinisher {
    private let deps: AppDependencies
    private var running: [UUID: Task<Void, Never>] = [:]
    private var stages: [UUID: MediaStage] = [:]
    private var notesErrors: [UUID: LLMError] = [:]
    private var activity: [UUID: LessonActivity] = [:]
    private var observers: [UUID: AsyncStream<LessonActivity?>.Continuation] = [:]

    var currentActivity: LessonActivity? {
        // Only one video renders at once. Prefer its measurable progress.
        activity.values.first { if case .video = $0 { return true }; return false }
            ?? activity.values.first
    }

    func activities() -> AsyncStream<LessonActivity?> {
        let token = UUID()
        let (stream, continuation) = AsyncStream<LessonActivity?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[token] = continuation
        continuation.yield(currentActivity)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(token) }
        }
        return stream
    }

    private func removeObserver(_ token: UUID) { observers[token] = nil }

    private func setActivity(_ value: LessonActivity?, for id: UUID) {
        activity[id] = value
        for observer in observers.values { observer.yield(currentActivity) }
    }

    private var producing: Set<UUID> = []
    private var deferredMedia: Set<UUID> = []
    private var recording: Set<UUID> = []
    private var watchers: [UUID: [UUID: AsyncStream<SessionChange>.Continuation]] = [:]

    public init(deps: AppDependencies) {
        self.deps = deps
    }

    /// Last media stage observed for a session, if any run produced one.
    public func mediaStage(for id: UUID) -> MediaStage? {
        stages[id]
    }

    /// Why the last final notes pass failed, if it did.
    public func notesError(for id: UUID) -> LLMError? {
        notesErrors[id]
    }

    /// The session being recorded looks like a crashed one on disk. While it
    /// is marked here, nothing in this actor touches it.
    public func beginRecording(_ id: UUID) async {
        recording.insert(id)
        // Cancellation preserves completed scenes. Don't wait for the render to unwind.
        let active = producing
        deferredMedia.formUnion(active)
        for session in active {
            await deps.media.cancel(session: session)
        }
    }

    public func endRecording(_ id: UUID) {
        recording.remove(id)
        for session in Array(deferredMedia) { resumeIfPossible(session) }
    }

    private func resumeIfPossible(_ id: UUID) {
        guard recording.isEmpty, running[id] == nil, deferredMedia.remove(id) != nil else { return }
        startRun(id, forceMedia: true)
    }

    /// Media progress and saved changes for one session, for as long as the
    /// caller keeps reading.
    public func changes(for id: UUID) -> AsyncStream<SessionChange> {
        let (stream, continuation) = AsyncStream<SessionChange>.makeStream(bufferingPolicy: .bufferingNewest(20))
        let token = UUID()
        watchers[id, default: [:]][token] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeWatcher(token, for: id) }
        }
        return stream
    }

    private func removeWatcher(_ token: UUID, for id: UUID) {
        watchers[id]?[token] = nil
        if watchers[id]?.isEmpty == true { watchers[id] = nil }
    }

    private func send(_ change: SessionChange, for id: UUID) {
        guard let current = watchers[id] else { return }
        for continuation in current.values { continuation.yield(change) }
    }

    /// Cancels any running continuation for the session and waits for it to
    /// stop, so deleting the folder afterwards cannot be undone by a late
    /// write.
    public func cancel(_ id: UUID) async {
        deferredMedia.remove(id)
        producing.remove(id)
        let task = running[id]
        task?.cancel()
        await deps.media.cancel(session: id)
        await task?.value
    }

    /// Continues one session through its remaining steps. Safe to call
    /// repeatedly and concurrently for the same session (calls join).
    public func continueSession(_ id: UUID, forceMedia: Bool = false) async {
        guard !recording.contains(id) else { return }
        while let existing = running[id] {
            await existing.value
            if !forceMedia { return }
            // A forced media request still gets its own run below, unless the
            // one it waited for already finished the session.
            if let meta = try? await deps.store.load(id), meta.phase == .ready { return }
        }
        await startRun(id, forceMedia: forceMedia).value
    }

    @discardableResult
    private func startRun(_ id: UUID, forceMedia: Bool) -> Task<Void, Never> {
        let task = Task {
            await self.perform(id, forceMedia: forceMedia)
            self.runEnded(id)
        }
        running[id] = task
        return task
    }

    /// Runs inside the task itself, so `running` is clear before any waiter resumes.
    private func runEnded(_ id: UUID) {
        running[id] = nil
        resumeIfPossible(id)
        send(.saved, for: id)
    }

    /// At launch, every session not yet `.ready` continues. Sessions still
    /// marked `.recording` were interrupted by a crash (or kill) and are
    /// recovered the same way.
    public func recoverAtLaunch() async {
        let metas = (try? await deps.store.list()) ?? []
        for meta in metas where meta.phase != .ready {
            if Task.isCancelled { return }
            await continueSession(meta.id)
        }
    }

    // MARK: - Steps

    private enum FillResult {
        case complete
        /// Try again later (model missing, transcription failed, cancelled).
        case waiting
    }

    private func perform(_ id: UUID, forceMedia: Bool) async {
        guard var meta = try? await deps.store.load(id) else { return }
        let directory = deps.sessionDirectory(id)
        var recovery = SessionRecoveryStore.load(from: directory)

        if meta.phase == .recording {
            // The app ended without Finish. Up to several seconds of words and
            // bookkeeping were never written, so check the audio after the
            // last saved word. Saved before the phase, or a second crash here
            // would hide that this check is still due.
            await addTailGap(id: id, recovery: &recovery)
            recovery.transcriptComplete = false
            persist(recovery, in: directory)
            meta.phase = .needsNotes
            await commit(meta)
        }

        // 1. Transcript gaps from the safety audio.
        if !recovery.transcriptComplete {
            let result = await fillGaps(id: id, meta: &meta, recovery: &recovery, directory: directory)
            persist(recovery, in: directory)
            await commit(meta)
            if Task.isCancelled || result == .waiting { return }
            send(.saved, for: id)
        }

        // 2. Safety audio goes away only now: transcript complete and saved.
        // An unfilled gap keeps it, so nothing is lost for good.
        if !deps.keepAudio, recovery.gaps.allSatisfy(\.filled) {
            let safety = deps.safetyAudioURL(id)
            if FileManager.default.fileExists(atPath: safety.path) {
                try? FileManager.default.removeItem(at: safety)
            }
        }

        // 3. Final notes pass.
        if meta.phase == .needsNotes {
            let transcript = (try? await deps.store.transcript(id)) ?? []
            if recovery.notesFinalized {
                // A previous run saved the final notes but died before the meta save.
                meta.phase = .needsMedia
                await commit(meta, title: try? await deps.store.notes(id)?.title)
            } else if transcript.isEmpty {
                recovery.notesFinalized = true
                persist(recovery, in: directory)
                // Nothing was said, so there is nothing to teach either.
                meta.phase = .ready
                await commit(meta)
            } else if await deps.provider.hasKey() {
                do {
                    setActivity(.notes, for: id)
                    defer { setActivity(nil, for: id) }
                    let finalNotes = try await deps.notes.finalize(
                        session: id, transcript: transcript, focusedSlot: meta.focusedSlot
                    )
                    try await deps.store.save(finalNotes, for: id)
                    recovery.notesFinalized = true
                    persist(recovery, in: directory)
                    notesErrors[id] = nil
                    meta.phase = .needsMedia
                    await commit(meta, title: finalNotes.title)
                } catch {
                    // Stays `.needsNotes`; the transcript and live notes are
                    // usable and a later run retries.
                    if !(error is CancellationError) {
                        notesErrors[id] = (error as? LLMError) ?? .invalidResponse
                    }
                }
                send(.saved, for: id)
            }
            if Task.isCancelled { return }
        }

        // 4. Media.
        // Not during a lecture: rendering heats the phone and slows speech.
        if meta.phase == .needsMedia, forceMedia || deps.autoMakeMedia {
            guard !Task.isCancelled else { return }
            if recording.isEmpty {
                await render(&meta)
            } else {
                deferredMedia.insert(id)
                stages[id] = .paused
                send(.media(.paused), for: id)
            }
        }

        guard !Task.isCancelled else { return }
        // 5. Sync saved work even if the video is waiting for a recording.
        await deps.sync.syncNow()
    }

    private func render(_ meta: inout SessionMeta) async {
        let id = meta.id
        let stream = await deps.media.produce(session: id)
        guard !Task.isCancelled else {
            await deps.media.cancel(session: id)
            return
        }
        producing.insert(id)
        defer {
            producing.remove(id)
            setActivity(nil, for: id)
        }
        if !recording.isEmpty {
            deferredMedia.insert(id)
            await deps.media.cancel(session: id)
        }
        var last: MediaStage?
        for await stage in stream {
            switch stage {
            case .planning: setActivity(.planning, for: id)
            case .narrating(let done, let total), .rendering(let done, let total):
                setActivity(.video(completed: done, total: total), for: id)
            case .finished, .failed, .paused: setActivity(nil, for: id)
            }
            last = stage
            stages[id] = stage
            send(.media(stage), for: id)
            if Task.isCancelled { break }
        }
        if Task.isCancelled { return }
        if case .finished = last {
            deferredMedia.remove(id)
            meta.phase = .ready
            await commit(meta)
        }
    }

    /// Saves the fields this actor owns. The user may have renamed the session
    /// or changed the focus since it was loaded, so those are read again.
    private func commit(_ meta: SessionMeta, title: String? = nil) async {
        var current = (try? await deps.store.load(meta.id)) ?? meta
        current.phase = meta.phase
        current.duration = max(current.duration, meta.duration)
        if let title, !title.isEmpty,
           !SessionRecoveryStore.load(from: deps.sessionDirectory(meta.id)).userRenamedTitle {
            current.title = title
        }
        try? await deps.store.save(current)
    }

    private func addTailGap(id: UUID, recovery: inout SessionRecovery) async {
        // An open gap already runs to the end of the file.
        guard recovery.openGapStart == nil else { return }
        let saved = (try? await deps.store.transcript(id)) ?? []
        let lastWord = saved.map(\.end).max() ?? 0
        let lastGap = recovery.gaps.compactMap(\.end).max() ?? 0
        recovery.gaps.append(SessionRecovery.Gap(start: max(lastWord, lastGap)))
    }

    /// Fills every unfilled gap. `.waiting` means the safety audio cannot be
    /// transcribed right now, so the caller keeps it and stops.
    private func fillGaps(
        id: UUID,
        meta: inout SessionMeta,
        recovery: inout SessionRecovery,
        directory: URL
    ) async -> FillResult {
        let safety = deps.safetyAudioURL(id)
        var existing = (try? await deps.store.transcript(id)) ?? []
        let duration = max(meta.duration, recovery.duration, existing.last?.end ?? 0)

        let pending = recovery.gaps.filter { !$0.filled }.sorted { $0.start < $1.start }
        guard !pending.isEmpty else {
            recovery.transcriptComplete = true
            recovery.duration = duration
            return .complete
        }
        guard FileManager.default.fileExists(atPath: safety.path) else {
            // Waiting cannot bring the audio back. Keep the gap on record and
            // let the notes work with the text there is.
            recovery.transcriptComplete = true
            return .complete
        }

        for gap in pending {
            // A second speech model next to the live one could use up the
            // phone's memory and end the recording.
            if Task.isCancelled || !recording.isEmpty { return .waiting }
            let end = gap.end ?? max(duration, gap.start)
            let words: [TranscriptWord]
            do {
                words = try await collectWords(url: safety, gap: gap, engine: meta.engine)
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? SpeechError) == .modelMissing {
                    return .waiting
                }
                // Unreadable audio must not block the notes forever.
                recovery.fillFailures += 1
                guard recovery.fillFailures >= 3 else { return .waiting }
                recovery.transcriptComplete = true
                return .complete
            }
            if Task.isCancelled { return .waiting }

            let accepted = deduplicated(words, gap: gap, existing: existing)
            if !accepted.isEmpty {
                let startID = (existing.map(\.id).max() ?? -1) + 1
                var builder = SegmentBuilder(startID: startID)
                var closed = builder.append(contentsOf: accepted)
                closed.append(contentsOf: builder.flush())
                var attributor = SpeakerAttributor()
                let labelled = attributor.label(closed)
                let decided = attributor.finalize(segments: labelled)
                do {
                    try await deps.store.append(decided, to: id)
                } catch {
                    return .waiting
                }
                existing.append(contentsOf: decided)
            }

            // Mark filled only after the append above is durable.
            if let index = recovery.gaps.firstIndex(where: { !$0.filled && $0.start == gap.start }) {
                recovery.gaps[index].end = end
                recovery.gaps[index].filled = true
            }
            recovery.lastSettledEnd = max(recovery.lastSettledEnd, end, existing.map(\.end).max() ?? 0)
            recovery.duration = max(recovery.duration, duration)
            recovery.transcriptComplete = recovery.gaps.allSatisfy { $0.filled }
            persist(recovery, in: directory)
        }

        meta.duration = max(meta.duration, recovery.duration, existing.map(\.end).max() ?? 0)
        recovery.transcriptComplete = true
        return .complete
    }

    private func collectWords(url: URL, gap: SessionRecovery.Gap, engine: SpeechEngineID) async throws -> [TranscriptWord] {
        var words: [TranscriptWord] = []
        // One second of lead-in and follow-on, so words at the edges are not
        // cut in half. `deduplicated` drops what lies outside the gap.
        let start = max(0, gap.start - 1)
        let end = gap.end.map { $0 + 1 }
        for try await event in deps.transcribeFile(url, start, end, engine) {
            if !recording.isEmpty { throw CancellationError() }
            switch event {
            case .words(let batch): words.append(contentsOf: batch)
            case .partial: break
            }
        }
        return words.sorted { $0.start < $1.start }
    }

    /// Drops words already in the transcript. A word counts as present when
    /// an existing word starts within 0.25 s and overlaps it by more than
    /// half the shorter word, or matches text within 0.1 s. This makes a
    /// repeated fill after a crash duplicate-free.
    private func deduplicated(
        _ words: [TranscriptWord],
        gap: SessionRecovery.Gap,
        existing: [TranscriptSegment]
    ) -> [TranscriptWord] {
        let nearby = (gap.start - 5)...((gap.end ?? .greatestFiniteMagnitude) + 5)
        let existingWords = existing.flatMap(\.words).filter { nearby.contains($0.start) }
        return words.filter { word in
            if word.start < gap.start - 0.05 { return false }
            if let end = gap.end, word.start >= end { return false }
            for other in existingWords {
                let startDelta = abs(other.start - word.start)
                if startDelta < 0.1, other.text == word.text { return false }
                let overlap = min(other.end, word.end) - max(other.start, word.start)
                let shorter = min(other.end - other.start, word.end - word.start)
                if startDelta < 0.25, overlap > 0.5 * shorter, shorter > 0 { return false }
            }
            return true
        }
    }

    private func persist(_ recovery: SessionRecovery, in directory: URL) {
        var merged = recovery
        // The user can rename while a long step runs here.
        merged.userRenamedTitle = SessionRecoveryStore.load(from: directory).userRenamedTitle
            || recovery.userRenamedTitle
        try? SessionRecoveryStore.save(merged, in: directory)
    }
}
