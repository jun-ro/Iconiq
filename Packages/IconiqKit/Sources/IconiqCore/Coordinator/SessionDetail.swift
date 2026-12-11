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

    public init(deps: AppDependencies, finisher: SessionFinisher, meta: SessionMeta) {
        self.deps = deps
        self.finisher = finisher
        self.meta = meta
    }

    public func load() async {
        if let loaded = try? await deps.store.load(meta.id) {
            meta = loaded
        }
        segments = (try? await deps.store.transcript(meta.id)) ?? []
        notes = try? await deps.store.notes(meta.id)
        if notes == nil, await deps.provider.hasKey() == false {
            notesStatus = .off
        } else if notesStatus == .off {
            notesStatus = .idle
        }
        mediaDirectory = try? await deps.store.mediaDirectory(meta.id)
        media = await finisher.mediaStage(for: meta.id)
        isSynced = await deps.sync.isSynced(meta.id)
        await recomputeHiddenWords()
    }

    public func rename(to title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != meta.title else { return }
        meta.title = trimmed
        var recovery = SessionRecoveryStore.load(from: deps.sessionDirectory(meta.id))
        recovery.userRenamedTitle = true
        try? SessionRecoveryStore.save(recovery, in: deps.sessionDirectory(meta.id))
        try? await deps.store.save(meta)
    }

    public func focus(on slot: Int?) async {
        meta.focusedSlot = slot
        try? await deps.store.save(meta)
    }

    public func retryNotes() async {
        notesStatus = .updating
        await finisher.continueSession(meta.id)
        await load()
        if notes != nil {
            notesStatus = .idle
        } else if await deps.provider.hasKey() == false {
            notesStatus = .off
        } else {
            notesStatus = .failed(.invalidResponse)
        }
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
            if let hidden = try? await cleaner.hiddenWords(in: segment, engine: meta.engine), !hidden.isEmpty {
                result[segment.id] = hidden
            }
        }
        hiddenWords = result
    }
}
