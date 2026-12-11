import Foundation

/// Continues a session after Finish, and again at app launch, from whatever
/// phase it reached. Every step is idempotent and persisted before the next
/// begins, so an app kill at any point resumes cleanly:
///
/// 1. Fill missing transcript gaps from the safety audio (`recovery.json`
///    records them; re-running de-duplicates by time and text).
/// 2. Delete the safety audio only after the completed transcript is saved,
///    and only when `keepAudio` is off.
/// 3. Final notes pass (`.needsNotes` while there is no key or on failure,
///    including 401; the transcript stays fully usable).
/// 4. Media when `autoMakeMedia` is on (or when forced by the detail screen).
/// 5. Sync.
public actor SessionFinisher {
    private let deps: AppDependencies
    private var running: [UUID: Task<Void, Never>] = [:]
    private var runningTokens: [UUID: UUID] = [:]
    private var stages: [UUID: MediaStage] = [:]

    public init(deps: AppDependencies) {
        self.deps = deps
    }

    /// Last media stage observed for a session, if any run produced one.
    public func mediaStage(for id: UUID) -> MediaStage? {
        stages[id]
    }

    /// Cancels any running continuation for the session and waits for it to
    /// stop, so deleting the folder afterwards cannot be undone by a late
    /// write.
    public func cancel(_ id: UUID) async {
        guard let task = running[id] else { return }
        task.cancel()
        await task.value
        if running[id] != nil {
            running[id] = nil
            runningTokens[id] = nil
        }
    }

    /// Continues one session through its remaining steps. Safe to call
    /// repeatedly and concurrently for the same session (calls join).
    public func continueSession(_ id: UUID, forceMedia: Bool = false) async {
        if let existing = running[id] {
            await existing.value
            if !forceMedia { return }
            // Fall through: a forced media request still gets its run below
            // unless the join already finished the session.
            if let meta = try? await deps.store.load(id), meta.phase == .ready { return }
        }
        let token = UUID()
        let task = Task { await self.perform(id, forceMedia: forceMedia) }
        running[id] = task
        runningTokens[id] = token
        await task.value
        if runningTokens[id] == token {
            running[id] = nil
            runningTokens[id] = nil
        }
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

    private func perform(_ id: UUID, forceMedia: Bool) async {
        guard var meta = try? await deps.store.load(id) else { return }
        let directory = deps.sessionDirectory(id)
        var recovery = SessionRecoveryStore.load(from: directory)

        if meta.phase == .recording {
            meta.phase = .needsNotes
            try? await deps.store.save(meta)
        }

        // 1. Transcript gaps from the safety audio.
        if !recovery.transcriptComplete {
            let filled = await fillGaps(id: id, meta: &meta, recovery: &recovery, directory: directory)
            if Task.isCancelled { return }
            if !filled {
                // Safety audio missing or transcription failed: persist what
                // we know and wait for a later retry. Nothing is deleted.
                persist(recovery, in: directory)
                try? await deps.store.save(meta)
                return
            }
        }

        // Gap-filled segments carry later ids than the live segments that
        // followed them. Renumber chronologically (atomically, when the
        // store is file-backed) so id order matches reading order before
        // notes cite segment ids.
        if recovery.transcriptComplete {
            let current = (try? await deps.store.transcript(id)) ?? []
            renumberChronologically(current, id: id)
            if Task.isCancelled { return }
        }

        // 2. Safety audio goes away only now: transcript complete and saved.
        persist(recovery, in: directory)
        if recovery.transcriptComplete, !deps.keepAudio {
            let safety = deps.safetyAudioURL(id)
            if FileManager.default.fileExists(atPath: safety.path) {
                try? FileManager.default.removeItem(at: safety)
            }
        }

        // 3. Final notes pass.
        if meta.phase == .needsNotes || meta.phase == .recording {
            let transcript = (try? await deps.store.transcript(id)) ?? []
            if transcript.isEmpty {
                recovery.notesFinalized = true
                meta.phase = .needsMedia
            } else if recovery.notesFinalized {
                meta.phase = .needsMedia
            } else if let existingNotes = try? await deps.store.notes(id),
                      existingNotes.coveredThrough >= (transcript.last?.id ?? -1) {
                // A previous run saved notes but died before the meta save.
                recovery.notesFinalized = true
                meta.phase = .needsMedia
                if !recovery.userRenamedTitle, !existingNotes.title.isEmpty {
                    meta.title = existingNotes.title
                }
            } else if await deps.provider.hasKey() {
                let focused = meta.focusedSlot
                if let finalNotes = try? await deps.notes.finalize(
                    session: id, transcript: transcript, focusedSlot: focused
                ) {
                    try? await deps.store.save(finalNotes, for: id)
                    if !recovery.userRenamedTitle, !finalNotes.title.isEmpty {
                        meta.title = finalNotes.title
                    }
                    recovery.notesFinalized = true
                    meta.phase = .needsMedia
                }
                // Any failure (401 included) leaves `.needsNotes`; the
                // transcript is complete and usable, a later run retries.
            }
            if Task.isCancelled {
                persist(recovery, in: directory)
                try? await deps.store.save(meta)
                return
            }
        }

        persist(recovery, in: directory)
        try? await deps.store.save(meta)

        // 4. Media.
        if meta.phase == .needsMedia, forceMedia || deps.autoMakeMedia {
            let stream = await deps.media.produce(session: id)
            var last: MediaStage?
            for await stage in stream {
                last = stage
                stages[id] = stage
                if Task.isCancelled { break }
            }
            if case .finished = last {
                meta.phase = .ready
            }
            persist(recovery, in: directory)
            try? await deps.store.save(meta)
            if Task.isCancelled { return }
        }

        // 5. Sync (best effort; failures stay visible in sync status and the
        //    next launch retries).
        if recovery.transcriptComplete {
            await deps.sync.syncNow()
        }
    }

    /// Fills every unfilled gap. Returns false when the safety audio cannot
    /// be transcribed right now, so the caller waits instead of deleting it.
    private func fillGaps(
        id: UUID,
        meta: inout SessionMeta,
        recovery: inout SessionRecovery,
        directory: URL
    ) async -> Bool {
        let safety = deps.safetyAudioURL(id)
        var existing = (try? await deps.store.transcript(id)) ?? []
        let duration = max(meta.duration, recovery.duration, existing.last?.end ?? 0)

        if recovery.gaps.allSatisfy({ $0.filled }) {
            // No recorded gap, but a crash may have lost the tail after the
            // last settled word. Treat that tail as a gap; de-duplication
            // makes this harmless when the words were in fact saved.
            if duration > recovery.lastSettledEnd + 0.25 {
                recovery.gaps.append(SessionRecovery.Gap(
                    start: recovery.lastSettledEnd, end: duration, filled: false
                ))
            }
        }

        let pending = recovery.gaps.filter { !$0.filled }.sorted { $0.start < $1.start }
        guard !pending.isEmpty else {
            recovery.transcriptComplete = true
            recovery.duration = duration
            return true
        }
        guard FileManager.default.fileExists(atPath: safety.path) else {
            return false
        }

        for gap in pending {
            if Task.isCancelled { return false }
            let end = gap.end ?? max(duration, gap.start)
            let words: [TranscriptWord]
            do {
                words = try await collectWords(url: safety, startTime: gap.start, engine: meta.engine)
            } catch {
                return false
            }
            if Task.isCancelled { return false }

            let accepted = deduplicated(words, gapStart: gap.start, existing: existing)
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
                    return false
                }
                existing.append(contentsOf: decided)
                existing.sort { $0.id < $1.id }
            }

            // Mark filled only after the append above is durable.
            if let index = recovery.gaps.firstIndex(where: { !$0.filled && $0.start == gap.start }) {
                recovery.gaps[index].end = end
                recovery.gaps[index].filled = true
            }
            recovery.lastSettledEnd = max(recovery.lastSettledEnd, end, existing.last?.end ?? 0)
            recovery.duration = max(recovery.duration, duration)
            recovery.transcriptComplete = recovery.gaps.allSatisfy { $0.filled }
            persist(recovery, in: directory)
        }

        meta.duration = max(meta.duration, recovery.duration, existing.last?.end ?? 0)
        return recovery.transcriptComplete
    }

    private func collectWords(url: URL, startTime: TimeInterval, engine: SpeechEngineID) async throws -> [TranscriptWord] {
        var words: [TranscriptWord] = []
        for try await event in deps.transcribeFile(url, startTime, engine) {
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
        gapStart: TimeInterval,
        existing: [TranscriptSegment]
    ) -> [TranscriptWord] {
        let existingWords = existing.flatMap(\.words)
        return words.filter { word in
            if word.start < gapStart - 0.05 { return false }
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
        try? SessionRecoveryStore.save(recovery, in: directory)
    }

    /// Rewrites the transcript file with ids reassigned in start-time order
    /// when they are not already. Only the file-backed store can be rewritten
    /// this way; other stores keep append order (ids still increase, and the
    /// detail screen is responsible for display order there).
    private func renumberChronologically(_ segments: [TranscriptSegment], id: UUID) {
        guard let fileStore = deps.store as? FileSessionStore, segments.count > 1 else { return }
        let chronological = segments.sorted { lhs, rhs in
            lhs.start != rhs.start ? lhs.start < rhs.start : lhs.id < rhs.id
        }
        let needsRewrite = zip(segments, chronological).contains { $0.id != $1.id }
            || segments.map(\.id) != chronological.map(\.id)
        guard needsRewrite else { return }
        let renumbered = chronological.enumerated().map { index, segment in
            TranscriptSegment(id: index, words: segment.words)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        var data = Data()
        for segment in renumbered {
            guard let line = try? encoder.encode(segment) else { return }
            data.append(line)
            data.append(0x0A)
        }
        let file = fileStore.root
            .appendingPathComponent(id.uuidString, isDirectory: true)
            .appendingPathComponent("transcript.jsonl")
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
