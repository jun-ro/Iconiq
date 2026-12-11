import Foundation
import XCTest
@testable import IconiqCore

struct World {
    let root: URL
    let store: FileSessionStore
    let clock: ManualClock
    let captures = CaptureFactory()
    let engines = EngineFactory()
    let trackers = TrackerFactory()
    let notes = FakeNotes()
    let provider: FakeProvider
    let llm = FakeLLM()
    let models = FakeModels()
    let sync = FakeSync()
    let media = FakeMedia()
    let voice = FakeVoiceMatching()
    let cleaner = FakeCleaner()
    let thermal = ThermalFake()
    let transcriber = TranscriberFake()
    let defaults: UserDefaults
    let finisher: SessionFinisher
    let deps: AppDependencies

    init(hasKey: Bool = true, clean: Bool = false) {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("iconiq-coord-\(UUID().uuidString)", isDirectory: true)
        store = FileSessionStore(root: root.appendingPathComponent("Sessions", isDirectory: true))
        clock = ManualClock()
        provider = FakeProvider(hasKey: hasKey)
        let suite = "iconiq-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        if clean { defaults.set(false, forKey: CoordinatorSettingsKey.autoMakeMedia) }

        let captureFactory = captures
        let engineFactory = engines
        let trackerFactory = trackers
        let notesFake = notes
        let syncFake = sync
        let mediaFake = media
        let llmFake = llm
        let modelsFake = models
        let voiceFake = voice
        let cleanerFake = cleaner
        let thermalFake = thermal
        let transcriberFake = transcriber
        let deps = AppDependencies(
            store: store,
            models: modelsFake,
            provider: provider,
            llm: llmFake,
            notes: notesFake,
            sync: syncFake,
            media: mediaFake,
            makeCapture: { url in captureFactory.make(url: url) },
            makeEngine: { id in engineFactory.make(id: id) },
            makeSpeakerTracker: { trackerFactory.make() },
            voiceMatching: voiceFake,
            cleaner: cleanerFake,
            transcribeFile: { url, start, end, engine in
                transcriberFake.transcribe(url: url, startTime: start, endTime: end, engine: engine)
            },
            thermalStates: { thermalFake.stream() },
            clock: clock,
            defaults: defaults,
            sessionsRoot: root.appendingPathComponent("Sessions", isDirectory: true)
        )
        self.deps = deps
        self.finisher = SessionFinisher(deps: deps)
    }

    @MainActor
    func makeController() -> AppController {
        AppController(deps: deps, finisher: finisher)
    }

    @MainActor
    func makeLiveSession(meta: SessionMeta, cleanup: Bool = false, focus: Bool = true) -> LiveSession {
        LiveSession(deps: deps, meta: meta, cleanupEnabled: cleanup, speakerFocusEnabled: focus)
    }

    func safetyURL(_ id: UUID) -> URL { deps.safetyAudioURL(id) }

    func writeSafetyFile(_ id: UUID) {
        let url = safetyURL(id)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data([0xCA, 0xFE]).write(to: url)
    }

    func saveSession(_ meta: SessionMeta, segments: [TranscriptSegment] = [], recovery: SessionRecovery? = nil) async throws -> SessionMeta {
        try await store.save(meta)
        if !segments.isEmpty { try await store.append(segments, to: meta.id) }
        if let recovery {
            try SessionRecoveryStore.save(recovery, in: deps.sessionDirectory(meta.id))
        } else {
            try? SessionRecoveryStore.save(SessionRecovery(), in: deps.sessionDirectory(meta.id))
        }
        return meta
    }
}

extension XCTestCase {
    /// Polls with yields only: no real sleeps anywhere in these tests.
    @MainActor
    func waitUntil(_ description: String, _ condition: @MainActor @escaping () async -> Bool) async {
        for _ in 0..<100_000 {
            if await condition() { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for: \(description)")
    }

    func word(_ text: String, _ start: TimeInterval, _ end: TimeInterval, speaker: SpeakerLabel = .pending) -> TranscriptWord {
        TranscriptWord(text: text, start: start, end: end, speaker: speaker)
    }
}
