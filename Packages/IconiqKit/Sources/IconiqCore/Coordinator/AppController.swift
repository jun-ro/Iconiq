import Foundation
import Observation

/// Root object handed to the interface. Owns the single live session, the
/// session list, persisted settings, and the `SessionFinisher` that runs at
/// launch and after every Finish.
@MainActor
@Observable
public final class AppController: AppControlling {
    public private(set) var sessions: [SessionMeta] = []
    public private(set) var isLoading = false
    public private(set) var loadError: String? = nil
    public private(set) var live: (any LiveSessionControlling)? = nil
    public private(set) var syncedSessions: Set<UUID> = []

    public var preferredEngine: SpeechEngineID {
        didSet { deps.defaults.set(preferredEngine.rawValue, forKey: CoordinatorSettingsKey.preferredEngine) }
    }
    public var speakerFocusEnabled: Bool {
        didSet { deps.defaults.set(speakerFocusEnabled, forKey: CoordinatorSettingsKey.speakerFocusEnabled) }
    }
    public var cleanupEnabled: Bool {
        didSet { deps.defaults.set(cleanupEnabled, forKey: CoordinatorSettingsKey.cleanupEnabled) }
    }
    public var keepAudio: Bool {
        didSet { deps.defaults.set(keepAudio, forKey: CoordinatorSettingsKey.keepAudio) }
    }
    public var autoMakeMedia: Bool {
        didSet { deps.defaults.set(autoMakeMedia, forKey: CoordinatorSettingsKey.autoMakeMedia) }
    }

    public let models: any ModelManaging
    public let provider: any ProviderConfiguring
    public let llm: any LLMCompleting
    public let sync: any SyncManaging

    @ObservationIgnored private var isStarting = false
    let deps: AppDependencies
    let finisher: SessionFinisher
    /// Not observed: views fill it while they draw.
    @ObservationIgnored private var detailCache: [UUID: SessionDetail] = [:]
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?

    public init(deps: AppDependencies, finisher: SessionFinisher? = nil) {
        self.deps = deps
        self.finisher = finisher ?? SessionFinisher(deps: deps)
        self.models = deps.models
        self.provider = deps.provider
        self.llm = deps.llm
        self.sync = deps.sync

        let storedEngine = deps.defaults.string(forKey: CoordinatorSettingsKey.preferredEngine)
        self.preferredEngine = storedEngine.flatMap(SpeechEngineID.init(rawValue:)) ?? .nemotron
        self.speakerFocusEnabled = deps.speakerFocusEnabledSetting
        self.cleanupEnabled = deps.cleanupEnabledSetting
        self.keepAudio = deps.keepAudio
        self.autoMakeMedia = deps.autoMakeMedia
    }

    // MARK: - Sessions

    /// Shows the saved sessions at once, then continues unfinished ones in the
    /// background. That can take minutes, so nothing waits for it.
    public func refresh() async {
        await reloadSessions()
        guard recoveryTask == nil else { return }
        recoveryTask = Task { [weak self] in
            await self?.finisher.recoverAtLaunch()
            guard let self else { return }
            self.recoveryTask = nil
            await self.reloadSessions()
        }
    }

    private func reloadSessions() async {
        isLoading = sessions.isEmpty
        defer { isLoading = false }
        do {
            sessions = try await deps.store.list()
            loadError = nil
        } catch {
            loadError = String(describing: error)
        }
        await updateSyncedSessions()
    }

    public func lessonActivities() async -> AsyncStream<LessonActivity?> {
        await finisher.activities()
    }

    public func startSession() async throws {
        guard live == nil, !isStarting else { throw CoordinatorError.sessionAlreadyLive }
        let now = deps.clock.now()
        let meta = SessionMeta(
            title: Self.dateTitle(now),
            createdAt: now,
            phase: .recording,
            engine: preferredEngine
        )
        isStarting = true
        defer { isStarting = false }
        // Before the first save: on disk this looks like a crashed session.
        await finisher.beginRecording(meta.id)
        do {
            try await deps.store.save(meta)
        } catch {
            await finisher.endRecording(meta.id)
            throw error
        }
        try? SessionRecoveryStore.save(SessionRecovery(), in: deps.sessionDirectory(meta.id))

        let session = LiveSession(
            deps: deps,
            meta: meta,
            cleanupEnabled: cleanupEnabled,
            speakerFocusEnabled: speakerFocusEnabled
        )
        session.onFinished = { [weak self] id in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.finisher.endRecording(id)
                await self.reloadSessions()
                if self.live?.meta.id == id { self.live = nil }
                await self.finisher.continueSession(id)
                // Also picks up older sessions that waited for this recording.
                await self.refresh()
            }
        }
        session.onDiscarded = { [weak self] id in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Together, so the list never shows a session that is gone.
                self.sessions.removeAll { $0.id == id }
                if self.live?.meta.id == id { self.live = nil }
                await self.finisher.endRecording(id)
                await self.reloadSessions()
            }
        }
        live = session
        do {
            try await session.start()
        } catch {
            live = nil
            try? await deps.store.delete(meta.id)
            await finisher.endRecording(meta.id)
            throw error
        }
        sessions = (try? await deps.store.list()) ?? sessions
    }

    public func detail(for id: UUID) -> any SessionDetailControlling {
        if let cached = detailCache[id] { return cached }
        let meta = sessions.first(where: { $0.id == id })
            ?? SessionMeta(id: id, title: "", engine: preferredEngine)
        let detail = SessionDetail(deps: deps, finisher: finisher, meta: meta)
        detailCache[id] = detail
        return detail
    }

    public func delete(_ id: UUID) async {
        if live?.meta.id == id {
            await live?.discard()
            live = nil
        }
        // Cancel finishing work first and wait for it, so no late write can
        // resurrect the folder after deletion.
        await finisher.cancel(id)
        detailCache[id] = nil
        try? await deps.store.delete(id)
        await finisher.endRecording(id)
        sessions.removeAll { $0.id == id }
        syncedSessions.remove(id)
    }

    // MARK: - Helpers

    private func updateSyncedSessions() async {
        var synced: Set<UUID> = []
        for meta in sessions where await deps.sync.isSynced(meta.id) {
            synced.insert(meta.id)
        }
        syncedSessions = synced
    }

    /// "10 Dec 2026 at 14:30" style title used until notes (or the user)
    /// give the session a real title.
    static func dateTitle(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
