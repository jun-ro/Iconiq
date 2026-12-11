import Foundation
import Observation

/// One finished session, loaded from the store. Renaming takes title control
/// away from the notes (recorded in `recovery.json`); notes retry and media
/// run through `SessionFinisher`, so they stay resumable.
@MainActor
@Observable
public final class SessionDetail: SessionDetailControlling {
    public private(set) var meta: SessionMeta
    public private(set) var segments: [TranscriptSegment] = []
    public private(set) var hiddenWords: [Int: Set<Int>] = [:]
    public private(set) var notes: LectureNotes? = nil
    public private(set) var notesStatus: NotesStatus = .idle
    public private(set) var media: MediaStage? = nil
    public private(set) var mediaDirectory: URL? = nil
    public private(set) var isSynced = false

    private let deps: AppDependencies
    private let finisher: SessionFinisher
    @ObservationIgnored private var watchTask: Task<Void, Never>?

    public init(deps: AppDependencies, finisher: SessionFinisher, meta: SessionMeta) {
        self.deps = deps
        self.finisher = finisher
        self.meta = meta
    }

    public func load() async {
        if watchTask == nil { watchChanges() }
        await reload()
    }

    /// Follows notes and media while the finisher works on this session.
    private func watchChanges() {
        let finisher = self.finisher
        let id = meta.id
        watchTask = Task { [weak self] in
            for await change in await finisher.changes(for: id) {
                guard let self else { return }
                switch change {
                case .media(let stage): self.media = stage
                case .saved: await self.reload()
                }
            }
        }
    }

    private func reload() async {
        if let loaded = try? await deps.store.load(meta.id) {
            meta = loaded
        }
        segments = (try? await deps.store.transcript(meta.id)) ?? []
        notes = try? await deps.store.notes(meta.id)
        if meta.phase != .needsNotes {
            notesStatus = .idle
        } else if await deps.provider.hasKey() == false {
            notesStatus = .off
        } else if let error = await finisher.notesError(for: meta.id) {
            notesStatus = .failed(error)
        } else if notesStatus == .off {
            notesStatus = .idle
        }
        mediaDirectory = try? await deps.store.mediaDirectory(meta.id)
        media = await finisher.mediaStage(for: meta.id)
        if media == nil, meta.phase == .ready {
            // Made in an earlier launch. The producer reports it without new work.
            for await stage in await deps.media.produce(session: meta.id) {
                media = stage
            }
        }
        isSynced = await deps.sync.isSynced(meta.id)
        await recomputeHiddenWords()
    }

    public func rename(to title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != meta.title else { return }
        // The finisher may have moved the session on since it was loaded.
        meta = (try? await deps.store.load(meta.id)) ?? meta
        meta.title = trimmed
        var recovery = SessionRecoveryStore.load(from: deps.sessionDirectory(meta.id))
        recovery.userRenamedTitle = true
        try? SessionRecoveryStore.save(recovery, in: deps.sessionDirectory(meta.id))
        try? await deps.store.save(meta)
    }

    public func focus(on slot: Int?) async {
        meta = (try? await deps.store.load(meta.id)) ?? meta
        meta.focusedSlot = slot
        try? await deps.store.save(meta)
    }

    public func retryNotes() async {
        notesStatus = .updating
        await finisher.continueSession(meta.id)
        notesStatus = .idle
        await load()
    }

    public func makeMedia() async {
        await finisher.continueSession(meta.id, forceMedia: true)
        await load()
    }

    private func recomputeHiddenWords() async {
        guard deps.cleanupEnabledSetting, let cleaner = deps.cleaner else {
            hiddenWords = [:]
            return
        }
        var result: [Int: Set<Int>] = [:]
        for segment in segments {
            if Task.isCancelled { return }
            if let hidden = try? await cleaner.hiddenWords(in: segment, engine: meta.engine), !hidden.isEmpty {
                result[segment.id] = hidden
            }
        }
        hiddenWords = result
    }
}
