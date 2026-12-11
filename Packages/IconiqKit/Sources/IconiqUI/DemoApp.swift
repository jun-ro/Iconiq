import Foundation
import Observation
import IconiqCore

/// Screens the demo can show, named by the `--demo` launch argument.
public enum DemoScreen: String, CaseIterable, Sendable {
    case home, empty, live, speakers, notes, media, settings, paused, largetext, download
}

/// In-memory `AppControlling` with realistic lecture content, for previews and screenshots.
/// Animations driven from this model settle on stable frames: level and elapsed are fixed.
@MainActor
@Observable
public final class DemoApp: AppControlling {
    public let screen: DemoScreen

    public var sessions: [SessionMeta]
    public var isLoading = false
    public var loadError: String? = nil
    public var live: (any LiveSessionControlling)?
    public var syncedSessions: Set<UUID>

    /// Nemotron is the default speech engine; Apple speech is a manual Settings choice.
    public var preferredEngine: SpeechEngineID = .nemotron
    public var speakerFocusEnabled = true
    public var cleanupEnabled = true
    public var keepAudio = false
    public var autoMakeMedia = true

    public let models: any ModelManaging
    public let provider: any ProviderConfiguring
    public let llm: any LLMCompleting
    public let sync: any SyncManaging

    private var details: [UUID: DemoDetail] = [:]

    public static let bayesID = UUID()
    public static let cellID = UUID()
    public static let supplyID = UUID()
    public static let marketID = UUID()

    public var isStableDemo: Bool { true }

    public init(screen: DemoScreen) {
        self.screen = screen
        let bayes = SessionMeta(id: Self.bayesID, title: "Bayes' theorem", createdAt: Date(), duration: 48 * 60,
                                phase: .ready, engine: .nemotron,
                                speakers: [SessionSpeaker(slot: 0, name: "Dr Lee", heardSeconds: 19 * 60),
                                            SessionSpeaker(slot: 1, name: nil, heardSeconds: 2 * 60)],
                                focusedSlot: 0)
        let cell = SessionMeta(id: Self.cellID, title: "Cell respiration", createdAt: Date(), duration: 72 * 60,
                               phase: .needsMedia, engine: .nemotron, speakers: [], focusedSlot: nil)
        let supply = SessionMeta(id: Self.supplyID, title: "Supply and demand",
                                 createdAt: Date().addingTimeInterval(-86_400), duration: 55 * 60,
                                 phase: .ready, engine: .nemotron, speakers: [], focusedSlot: nil)
        let market = SessionMeta(id: Self.marketID, title: "Market failure",
                                 createdAt: Date().addingTimeInterval(-86_400 - 3600), duration: 41 * 60,
                                 phase: .needsNotes, engine: .nemotron, speakers: [], focusedSlot: nil)
        sessions = screen == .empty ? [] : [bayes, cell, supply, market]
        syncedSessions = [Self.bayesID, Self.supplyID]

        let modelManager = DemoModelManager(screen: screen)
        models = modelManager
        provider = DemoProvider()
        llm = DemoLLM()
        sync = DemoSync(synced: [Self.bayesID, Self.supplyID], modelManager: modelManager)

        switch screen {
        case .live, .speakers, .notes:
            live = DemoLiveSession(app: self, status: .recording, elapsed: 1458)
        case .paused:
            live = DemoLiveSession(app: self, status: .paused, elapsed: 1466)
        case .largetext:
            live = DemoLiveSession(app: self, status: .recording, elapsed: 1458)
        case .home, .empty, .media, .settings, .download:
            live = nil
        }
    }

    /// Convenience matching the launch-argument spelling used in scripts.
    public convenience init(screenName: String) {
        self.init(screen: DemoScreen(rawValue: screenName) ?? .home)
    }

    public func refresh() async {}

    public func startSession() async throws {
        let session = DemoLiveSession(app: self, status: .recording, elapsed: 0)
        live = session
    }

    public func detail(for id: UUID) -> any SessionDetailControlling {
        if let existing = details[id] { return existing }
        let meta = sessions.first { $0.id == id }
            ?? SessionMeta(id: id, title: "Bayes' theorem", duration: 48 * 60, phase: .ready, engine: .nemotron)
        let detail = DemoDetail(app: self, meta: meta)
        details[id] = detail
        return detail
    }

    public func delete(_ id: UUID) async {
        sessions.removeAll { $0.id == id }
        syncedSessions.remove(id)
        details[id] = nil
    }

    func updateTitle(_ id: UUID, _ title: String) {
        if let i = sessions.firstIndex(where: { $0.id == id }) { sessions[i].title = title }
    }

    func liveFinished(_ liveSession: DemoLiveSession) {
        if let i = sessions.firstIndex(where: { $0.id == Self.bayesID }) {
            sessions[i].phase = .ready
            sessions[i].duration = 48 * 60
            sessions[i].focusedSlot = liveSession.meta.focusedSlot
            sessions[i].speakers = liveSession.meta.speakers
        }
        self.live = nil
    }

    func setFocused(_ slot: Int?) {
        if let i = sessions.firstIndex(where: { $0.id == Self.bayesID }) {
            sessions[i].focusedSlot = slot
        }
    }
}

// MARK: - Demo content shared by live + finished

enum DemoContent {
    static let sentences: [(slot: Int, text: String)] = [
        (0, "The prior is how common the disease is before anyone takes a test."),
        (1, "Is that the same as the base rate?"),
        (0, "Yes, exactly. Here it is one in a hundred people."),
        (0, "So most of the people you test are healthy."),
        (0, "That is why one positive result can mislead you."),
    ]

    static func segments(count: Int) -> [TranscriptSegment] {
        let starts: [TimeInterval] = [192, 300, 700, 760, 840]
        return sentences.prefix(count).enumerated().map { index, item in
            var time = starts[min(index, starts.count - 1)]
            let words = item.text.split(separator: " ").map { String($0) }
            let segment = TranscriptSegment(id: index, words: words.enumerated().map { wi, w in
                let start = time
                let end = start + 0.2 + Double(w.count) * 0.032
                time = end
                return TranscriptWord(text: w, start: start, end: end, speaker: .slot(item.slot))
            })
            return segment
        }
    }

    static var notes: LectureNotes {
        LectureNotes(title: "Bayes' theorem", revision: 3, sections: [
            NoteSection(id: "s1", title: "Three quantities", bullets: [
                NoteBullet(id: "b1", text: "Prior: how common the disease is", sources: [0]),
                NoteBullet(id: "b2", text: "Sensitivity: positive when ill", sources: [0]),
                NoteBullet(id: "b3", text: "False positives: positive when healthy", sources: [0]),
            ]),
            NoteSection(id: "s2", title: "Worked example", bullets: [
                NoteBullet(id: "b4", text: "1 in 100 people has the disease", sources: [2]),
                NoteBullet(id: "b5", text: "Most people tested are healthy", sources: [3]),
                NoteBullet(id: "b6", text: "A positive test means about a 1 in 12 chance: $P(D|+) = \\frac{0.9}{0.9+9.9}$", sources: [4]),
            ]),
        ], coveredThrough: 4)
    }

    static var mediaResult: MediaResult {
        MediaResult(videoFileName: "lesson.mp4", videoDuration: 160, stills: [
            .init(id: "still1", fileName: "still1.png", altText: "Prior, sensitivity and false positives labelled on a simple diagram."),
            .init(id: "still2", fileName: "still2.png", altText: "Worked example: 1 in 100 people has the disease."),
            .init(id: "still3", fileName: "still3.png", altText: "Why one positive result can mislead you."),
        ], droppedScenes: 0)
    }
}

// MARK: - Demo live session

@MainActor
@Observable
final class DemoLiveSession: LiveSessionControlling {
    var meta: SessionMeta
    var status: RecordingStatus
    var elapsed: TimeInterval
    var level: Float
    var activeSlot: Int?
    var segments: [TranscriptSegment]
    var hiddenWords: [Int: Set<Int>] = [:]
    var partialText: String
    var notes: LectureNotes
    var notesStatus: NotesStatus = .idle
    var speakerFocus: SpeakerFocusStatus = .active
    var suggestion: VoiceSuggestion? = nil

    private weak var app: DemoApp?

    init(app: DemoApp, status: RecordingStatus, elapsed: TimeInterval) {
        self.app = app
        self.status = status
        self.elapsed = elapsed
        self.level = status == .paused ? 0 : 0.72
        self.activeSlot = 0
        self.meta = SessionMeta(id: DemoApp.bayesID, title: "Bayes' theorem", createdAt: Date(), duration: elapsed,
                                phase: .recording, engine: .nemotron,
                                speakers: [SessionSpeaker(slot: 0, name: "Dr Lee", heardSeconds: 19 * 60),
                                            SessionSpeaker(slot: 1, name: nil, heardSeconds: 2 * 60)],
                                focusedSlot: 0)
        // Settled up to "Yes," with the rest partial, like the mockup live frame.
        let full = DemoContent.segments(count: 3)
        if let last = full.last {
            let firstWord = Array(last.words.prefix(1))
            segments = Array(full.dropLast()) + [TranscriptSegment(id: last.id, words: firstWord)]
        } else { segments = full }
        partialText = "exactly. Here it is one in a hundred people."
        notes = LectureNotes(title: "Bayes' theorem", revision: 2, sections: [
            DemoContent.notes.sections[0],
            NoteSection(id: "s2", title: "Worked example", bullets: [
                NoteBullet(id: "b4", text: "1 in 100 people has the disease", sources: [2]),
                NoteBullet(id: "b5", text: "Most people tested are healthy", sources: [3]),
            ]),
        ], coveredThrough: 2)
    }

    func pause() { if status == .recording { status = .paused; level = 0 } }
    func resume() { if status == .paused { status = .recording; level = 0.72 } }

    func focus(on slot: Int?) {
        meta.focusedSlot = slot
        app?.setFocused(slot)
    }
    func rename(slot: Int, to name: String) {
        if let i = meta.speakers.firstIndex(where: { $0.slot == slot }) { meta.speakers[i].name = name }
    }
    func answerSuggestion(accept: Bool) { suggestion = nil }
    func rememberVoice(slot: Int) async throws {}
    func finish() async { app?.liveFinished(self) }
    func discard() async { app?.live = nil }
}

// MARK: - Demo detail

@MainActor
@Observable
final class DemoDetail: SessionDetailControlling {
    var meta: SessionMeta
    var segments: [TranscriptSegment]
    var hiddenWords: [Int: Set<Int>] = [:]
    var notes: LectureNotes?
    var notesStatus: NotesStatus = .idle
    var media: MediaStage?
    var mediaDirectory: URL? = nil
    var isSynced: Bool

    private weak var app: DemoApp?

    init(app: DemoApp, meta: SessionMeta) {
        self.app = app
        self.meta = meta
        self.segments = DemoContent.segments(count: 5)
        self.notes = meta.phase == .needsNotes ? nil : DemoContent.notes
        self.notesStatus = meta.phase == .needsNotes ? .waitingForNetwork : .idle
        self.media = meta.phase == .ready ? .finished(DemoContent.mediaResult)
            : (meta.phase == .needsMedia ? .narrating(done: 2, total: 5) : nil)
        self.isSynced = app.syncedSessions.contains(meta.id)
    }

    func load() async {}
    func rename(to title: String) async { meta.title = title; app?.updateTitle(meta.id, title) }
    func focus(on slot: Int?) async { meta.focusedSlot = slot; app?.setFocused(slot) }
    func retryNotes() async { notes = DemoContent.notes; notesStatus = .idle; if meta.phase == .needsNotes { meta.phase = .ready } }
    func makeMedia() async { media = .finished(DemoContent.mediaResult); if meta.phase == .needsMedia { meta.phase = .ready } }
}

// MARK: - Demo service stubs

@MainActor
final class DemoModelManager: ModelManaging {
    private var states: [ModelID: ModelState]

    init(screen: DemoScreen) {
        let nemotron: ModelState
        switch screen {
        case .download: nemotron = .downloading(fraction: 0.42)
        case .settings: nemotron = .downloading(fraction: 0.62)
        case .live, .speakers, .notes, .paused, .largetext, .media: nemotron = .installed
        case .home, .empty: nemotron = .notInstalled(approximateBytes: 600_000_000)
        }
        states = [
            .appleSpeech: .installed,
            .nemotronSpeech: nemotron,
            .speakerFocus: .notInstalled(approximateBytes: 95_000_000),
            .voiceMatch: .notInstalled(approximateBytes: 28_000_000),
            .speechCleanup: .installed,
        ]
    }
    func state(of model: ModelID) async -> ModelState { states[model] ?? .unavailable(reason: "Not available") }
    func updates(for model: ModelID) async -> AsyncStream<ModelState> {
        AsyncStream { continuation in continuation.yield(states[model] ?? .notInstalled(approximateBytes: nil)); continuation.finish() }
    }
    func install(_ model: ModelID, allowCellular: Bool) async { states[model] = .installed }
    func cancel(_ model: ModelID) async { states[model] = .notInstalled(approximateBytes: 600_000_000) }
    func remove(_ model: ModelID) async throws { states[model] = .notInstalled(approximateBytes: 600_000_000) }
}

@MainActor
final class DemoProvider: ProviderConfiguring {
    func settings() async -> ProviderSettings? {
        ProviderSettings(preset: .openCodeGo, baseURL: ProviderDefaults.baseURL(for: .openCodeGo), model: "deepseek-v4.1-flash")
    }
    func hasKey() async -> Bool { true }
    func save(_ settings: ProviderSettings, key: String?) async throws {}
    func removeKey() async throws {}
}

@MainActor
final class DemoLLM: LLMCompleting {
    func complete(_ request: LLMRequest) async throws -> String { "{}" }
    func models() async throws -> [LLMModel] {
        [
            LLMModel(id: "deepseek-v4.1-flash", name: "DeepSeek V4.1 Flash", supportsJSONSchema: true),
            LLMModel(id: "glm-5.3-flash", name: "GLM 5.3 Flash", supportsJSONSchema: true),
            LLMModel(id: "gpt-5-mini", name: "GPT-5 Mini", supportsJSONSchema: true),
        ]
    }
}

@MainActor
final class DemoSync: SyncManaging {
    private let synced: Set<UUID>
    private weak var modelManager: DemoModelManager?
    init(synced: Set<UUID>, modelManager: DemoModelManager) { self.synced = synced; self.modelManager = modelManager }
    func settings() async -> SyncSettings {
        SyncSettings(kind: .tailscale, serverURL: URL(string: "https://my-pc.example.ts.net/iconiq"),
                     username: "you", folderName: "Iconiq", wifiOnly: true, includeVideos: true)
    }
    func save(_ settings: SyncSettings, password: String?) async throws {}
    func connectGoogleDrive() async throws {}
    func disconnect() async throws {}
    func test() async throws {}
    func syncNow() async {}
    func statuses() async -> AsyncStream<SyncStatus> {
        AsyncStream { continuation in
            continuation.yield(.idle(lastSync: Date().addingTimeInterval(-120))); continuation.finish()
        }
    }
    func isSynced(_ session: UUID) async -> Bool { synced.contains(session) }
}
