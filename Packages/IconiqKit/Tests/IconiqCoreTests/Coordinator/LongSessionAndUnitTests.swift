import Foundation
import XCTest
@testable import IconiqCore

final class LongSessionAndUnitTests: XCTestCase {
    /// Simulated 3-hour lecture through the full LiveSession pipeline with an
    /// in-memory store: 27,000 words and 1.08M speaker frames. Pipeline state
    /// (frame buffer, pending words, audio ring) must stay bounded.
    func testThreeHourLiveSessionStaysBounded() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("iconiq-long-\(UUID().uuidString)", isDirectory: true)
        let store = MemoryStore(root: root)
        let clock = ManualClock()
        let captures = CaptureFactory()
        let engines = EngineFactory()
        let trackers = TrackerFactory()
        let notes = FakeNotes()
        let thermal = ThermalFake()
        let defaults = UserDefaults(suiteName: "iconiq-long-\(UUID().uuidString)") ?? .standard
        let deps = AppDependencies(
            store: store,
            models: FakeModels(),
            provider: FakeProvider(),
            llm: FakeLLM(),
            notes: notes,
            sync: FakeSync(),
            media: FakeMedia(),
            makeCapture: { url in captures.make(url: url) },
            makeEngine: { id in engines.make(id: id) },
            makeSpeakerTracker: { trackers.make() },
            voiceMatching: nil,
            cleaner: nil,
            transcribeFile: { _, _, _ in
                let (stream, continuation) = AsyncThrowingStream<SpeechEvent, Error>.makeStream()
                continuation.finish()
                return stream
            },
            thermalStates: { thermal.stream() },
            clock: clock,
            defaults: defaults,
            sessionsRoot: root
        )
        let meta = SessionMeta(title: "Long", engine: .nemotron)
        try await store.save(meta)
        let live = LiveSession(deps: deps, meta: meta, cleanupEnabled: false, speakerFocusEnabled: true)
        try await live.start()
        let capture = captures.at(0)
        let engine = engines.at(0)
        let tracker = trackers.at(0)

        // 1080 blocks of 10 s. Audio chunks carry startSample only for the
        // ring/elapsed bookkeeping (one 0.1 s buffer sample row per second of
        // session time keeps this test light while times stay honest).
        for block in 0..<1080 {
            let blockStart = Double(block) * 10
            var probs: [Float] = []
            probs.reserveCapacity(2000)
            for _ in 0..<1000 { probs.append(contentsOf: [0.9, 0.1]) }
            await tracker.emitFrames(SpeakerFrames(
                firstFrame: block * 1000, slotCount: 2, probabilities: probs
            ))
            capture.emitChunk(start: blockStart, seconds: 0.01)
            var words: [TranscriptWord] = []
            for w in 0..<25 {
                let index = block * 25 + w
                let start = blockStart + Double(w) * 0.4
                let text = (index + 1) % 10 == 0 ? "word\(index)." : "word\(index)"
                words.append(TranscriptWord(text: text, start: start, end: start + 0.3))
            }
            await engine.emitWords(words)
            if block % 120 == 0 {
                XCTAssertLessThanOrEqual(live.bufferedAudioSampleCount, 480_000)
                let frames = await live.pipeline.bufferedFrameCount
                XCTAssertLessThanOrEqual(frames, 6_000)
            }
        }

        await waitUntil("all 27,000 words processed live") {
            live.segments.reduce(0) { $0 + $1.words.count } == 27_000
        }
        XCTAssertEqual(live.segments.map(\.id), Array(0..<live.segments.count))
        XCTAssertTrue(live.segments.allSatisfy { $0.words.count <= 40 })
        XCTAssertLessThanOrEqual(await live.pipeline.bufferedFrameCount, 6_000)
        XCTAssertLessThanOrEqual(await live.pipeline.pendingWordCount, 40)
        XCTAssertLessThanOrEqual(live.bufferedAudioSampleCount, 480_000)
        XCTAssertLessThanOrEqual(live.recentSegmentCountForVoice, 2_000)
        XCTAssertEqual(live.elapsed, 10_790, accuracy: 0.05)

        await live.finish()
        let stored = try await store.transcript(meta.id)
        XCTAssertEqual(stored.reduce(0) { $0 + $1.words.count }, 27_000)
    }

    func testBoundedQueueDropsAndDelivers() async {
        let queue = BoundedQueue<Int>(capacity: 2)
        XCTAssertTrue(await queue.enqueue(1))
        XCTAssertTrue(await queue.enqueue(2))
        XCTAssertFalse(await queue.enqueue(3))
        XCTAssertEqual(await queue.droppedCount, 1)
        XCTAssertEqual(await queue.dequeue(), 1)
        XCTAssertEqual(await queue.dequeue(), 2)
        // Waiting dequeue resolves on enqueue.
        let waiting = Task { await queue.dequeue() }
        await Task.yield()
        _ = await queue.enqueue(9)
        XCTAssertEqual(await waiting.value, 9)
        // Cancellation unblocks a waiting dequeue with nil.
        let cancelled = Task { await queue.dequeue() }
        await Task.yield()
        cancelled.cancel()
        let result = await cancelled.value
        XCTAssertNil(result)
    }

    func testRecoveryStoreRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("iconiq-rec-\(UUID().uuidString)", isDirectory: true)
        let recovery = SessionRecovery(
            gaps: [SessionRecovery.Gap(start: 12, end: 20, filled: false)],
            transcriptComplete: false,
            lastSettledEnd: 12,
            duration: 20,
            userRenamedTitle: true,
            notesFinalized: false
        )
        try SessionRecoveryStore.save(recovery, in: directory)
        XCTAssertEqual(SessionRecoveryStore.load(from: directory), recovery)
        XCTAssertEqual(SessionRecoveryStore.load(from: directory.appendingPathComponent("missing")), SessionRecovery())
    }
}
