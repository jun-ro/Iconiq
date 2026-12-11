import Foundation
import XCTest
@testable import IconiqCore

final class FinisherAndControllerTests: XCTestCase {
    private func seed(
        _ world: World,
        phase: SessionPhase,
        segments: [TranscriptSegment],
        recovery: SessionRecovery,
        duration: TimeInterval
    ) async throws -> SessionMeta {
        let meta = SessionMeta(title: "Lecture", duration: duration, phase: phase, engine: .nemotron)
        _ = try await world.saveSession(meta, segments: segments, recovery: recovery)
        world.writeSafetyFile(meta.id)
        return meta
    }

    func testCrashRecoveryFromRecordingPhaseFillsGapAndFinishes() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("First.", 0, 1)])
        let meta = try await seed(world, phase: .recording, segments: [seg], recovery: SessionRecovery(
            gaps: [SessionRecovery.Gap(start: 1, end: 2, filled: false)],
            lastSettledEnd: 1, duration: 2
        ), duration: 2)
        world.transcriber.script = [word("Second.", 1, 2)]

        // A fresh finisher stands in for the relaunched app.
        let finisher = SessionFinisher(deps: world.deps)
        await finisher.recoverAtLaunch()

        let loaded = try await world.store.load(meta.id)
        XCTAssertEqual(loaded.phase, .ready)
        let transcript = try await world.store.transcript(meta.id)
        XCTAssertEqual(transcript.flatMap(\.words).map(\.text), ["First.", "Second."])
        XCTAssertEqual(transcript.map(\.id), [0, 1])
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.safetyURL(meta.id).path))
        XCTAssertEqual(await world.notes.finalizeCalls, 1)
        XCTAssertEqual(await world.media.produceCalls, 1)
        XCTAssertGreaterThanOrEqual(await world.sync.syncNowCalls, 1)
    }

    func testCrashAfterNotesSavedDoesNotRepeatFinalize() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("Done.", 0, 1)])
        let meta = try await seed(world, phase: .needsNotes, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1
        ), duration: 1)
        try await world.store.save(LectureNotes(title: "Saved", revision: 1, coveredThrough: 0), for: meta.id)

        let finisher = SessionFinisher(deps: world.deps)
        await finisher.continueSession(meta.id)

        XCTAssertEqual(await world.notes.finalizeCalls, 0, "notes already saved before the crash")
        let loaded = try await world.store.load(meta.id)
        XCTAssertEqual(loaded.phase, .ready)
        XCTAssertEqual(loaded.title, "Saved")
    }

    func testCrashAtMediaStepResumesMediaOnly() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("Done.", 0, 1)])
        let meta = try await seed(world, phase: .needsMedia, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1, notesFinalized: true
        ), duration: 1)
        let finisher = SessionFinisher(deps: world.deps)
        await finisher.continueSession(meta.id)
        XCTAssertEqual(await world.notes.finalizeCalls, 0)
        XCTAssertEqual(await world.media.produceCalls, 1)
        XCTAssertEqual(try await world.store.load(meta.id).phase, .ready)
    }

    func testAutoMakeMediaOffWaitsUntilForced() async throws {
        let world = World(clean: true)
        let seg = TranscriptSegment(id: 0, words: [word("Done.", 0, 1)])
        let meta = try await seed(world, phase: .needsMedia, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1, notesFinalized: true
        ), duration: 1)
        let finisher = SessionFinisher(deps: world.deps)
        await finisher.continueSession(meta.id)
        XCTAssertEqual(await world.media.produceCalls, 0)
        XCTAssertEqual(try await world.store.load(meta.id).phase, .needsMedia)
        await finisher.continueSession(meta.id, forceMedia: true)
        XCTAssertEqual(await world.media.produceCalls, 1)
        XCTAssertEqual(try await world.store.load(meta.id).phase, .ready)
    }

    func testCrashWithoutRecoveryTailDeduplicates() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("Kept.", 0, 1)])
        // No recovery file at all (saveSession writes an empty one only when
        // recovery is nil; remove it to simulate the oldest crash).
        let meta = SessionMeta(title: "Lecture", duration: 2, phase: .recording, engine: .nemotron)
        try await world.store.save(meta)
        try await world.store.append([seg], to: meta.id)
        world.writeSafetyFile(meta.id)
        world.transcriber.script = [word("Kept.", 0, 1), word("Tail.", 1, 2)]

        let finisher = SessionFinisher(deps: world.deps)
        await finisher.continueSession(meta.id)
        let transcript = try await world.store.transcript(meta.id)
        XCTAssertEqual(transcript.flatMap(\.words).map(\.text), ["Kept.", "Tail."])
        XCTAssertEqual(try await world.store.load(meta.id).phase, .ready)
    }

    func testKillDuringNotesGateThenRetrySucceeds() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("Done.", 0, 1)])
        let meta = try await seed(world, phase: .needsNotes, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1
        ), duration: 1)
        await world.notes.closeGate()
        let finisher = SessionFinisher(deps: world.deps)
        let task = Task { await finisher.continueSession(meta.id) }
        await waitUntil("finalize entered") { await world.notes.finalizeCalls == 1 }
        // "Kill" the run: cancel, then let the gated call observe cancellation.
        let cancelling = Task { await finisher.cancel(meta.id) }
        await world.notes.releaseGate()
        await cancelling.value
        _ = await task.value
        XCTAssertEqual(try await world.store.load(meta.id).phase, .needsNotes)
        // Relaunch: a fresh finisher completes the notes pass.
        let relaunched = SessionFinisher(deps: world.deps)
        await relaunched.continueSession(meta.id)
        XCTAssertEqual(try await world.store.load(meta.id).phase, .ready)
        XCTAssertGreaterThanOrEqual(await world.notes.finalizeCalls, 2)
    }

    func testNotes401WaitsInNeedsNotesWithTranscriptUsable() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("Usable.", 0, 1)])
        let meta = try await seed(world, phase: .needsNotes, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1
        ), duration: 1)
        await world.notes.setFinalizeError(LLMError.unauthorized)
        let finisher = SessionFinisher(deps: world.deps)
        await finisher.continueSession(meta.id)
        XCTAssertEqual(try await world.store.load(meta.id).phase, .needsNotes)
        let transcript = try await world.store.transcript(meta.id)
        XCTAssertEqual(transcript.flatMap(\.words).map(\.text), ["Usable."])

        await world.notes.setFinalizeError(nil)
        await finisher.continueSession(meta.id)
        XCTAssertEqual(try await world.store.load(meta.id).phase, .ready)
    }

    func testNoAPIKeyWaitsInNeedsNotes() async throws {
        let world = World(hasKey: false)
        let seg = TranscriptSegment(id: 0, words: [word("Silent.", 0, 1)])
        let meta = try await seed(world, phase: .needsNotes, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1
        ), duration: 1)
        let finisher = SessionFinisher(deps: world.deps)
        await finisher.continueSession(meta.id)
        XCTAssertEqual(await world.notes.finalizeCalls, 0, "no key means no final pass attempted")
        XCTAssertEqual(try await world.store.load(meta.id).phase, .needsNotes)
        XCTAssertEqual(try await world.store.transcript(meta.id).first?.text, "Silent.")
    }

    func testKeepAudioKeepsSafetyFile() async throws {
        let world = World()
        world.defaults.set(true, forKey: CoordinatorSettingsKey.keepAudio)
        let seg = TranscriptSegment(id: 0, words: [word("Kept.", 0, 1)])
        let meta = try await seed(world, phase: .recording, segments: [seg], recovery: SessionRecovery(
            gaps: [SessionRecovery.Gap(start: 1, end: 2, filled: false)],
            lastSettledEnd: 1, duration: 2
        ), duration: 2)
        world.transcriber.script = [word("Audio.", 1, 2)]
        let finisher = SessionFinisher(deps: world.deps)
        await finisher.continueSession(meta.id)
        XCTAssertEqual(try await world.store.load(meta.id).phase, .ready)
        XCTAssertTrue(FileManager.default.fileExists(atPath: world.safetyURL(meta.id).path), "keepAudio keeps the safety file")
    }

    func testMissingSafetyAudioNeverDeletesAndWaits() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("First.", 0, 1)])
        let meta = SessionMeta(title: "Lecture", duration: 2, phase: .needsNotes, engine: .nemotron)
        _ = try await world.saveSession(meta, segments: [seg], recovery: SessionRecovery(
            gaps: [SessionRecovery.Gap(start: 1, end: 2, filled: false)],
            lastSettledEnd: 1, duration: 2
        ))
        // No safety file written.
        let finisher = SessionFinisher(deps: world.deps)
        await finisher.continueSession(meta.id)
        XCTAssertEqual(try await world.store.load(meta.id).phase, .needsNotes)
        XCTAssertEqual(try await world.store.transcript(meta.id).flatMap(\.words).map(\.text), ["First."])
    }

    func testUserRenamedTitleSurvivesNotes() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("Done.", 0, 1)])
        let meta = try await seed(world, phase: .needsNotes, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1, userRenamedTitle: true
        ), duration: 1)
        var renamed = meta
        renamed.title = "My own title"
        try await world.store.save(renamed)
        let finisher = SessionFinisher(deps: world.deps)
        await finisher.continueSession(meta.id)
        XCTAssertEqual(try await world.store.load(meta.id).title, "My own title")
    }

    // MARK: - AppController

    func testSettingsPersistAndDefaultEngineIsNemotron() async {
        let world = World()
        let controller = world.makeController()
        XCTAssertEqual(controller.preferredEngine, .nemotron)
        XCTAssertTrue(controller.autoMakeMedia)
        XCTAssertFalse(controller.cleanupEnabled)
        XCTAssertFalse(controller.keepAudio)
        controller.preferredEngine = .apple
        controller.cleanupEnabled = true
        controller.keepAudio = true
        controller.autoMakeMedia = false
        let again = world.makeController()
        XCTAssertEqual(again.preferredEngine, .apple)
        XCTAssertTrue(again.cleanupEnabled)
        XCTAssertTrue(again.keepAudio)
        XCTAssertFalse(again.autoMakeMedia)
    }

    func testOnlyOneLiveSessionAndDeleteCancelsWorkFirst() async throws {
        let world = World()
        let controller = world.makeController()
        try await controller.startSession()
        do {
            try await controller.startSession()
            XCTFail("second live session must throw")
        } catch CoordinatorError.sessionAlreadyLive {
        }
        let id = try XCTUnwrap(controller.live?.meta.id)
        await controller.delete(id)
        XCTAssertNil(controller.live)
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.deps.sessionDirectory(id).path))
        XCTAssertEqual(try await world.store.list().count, 0)
        // A new session may start after deletion.
        try await controller.startSession()
        XCTAssertNotNil(controller.live)
        await controller.live?.discard()
    }

    func testFinishTwiceIsSafe() async throws {
        let world = World()
        let controller = world.makeController()
        try await controller.startSession()
        let live = try XCTUnwrap(controller.live as? LiveSession)
        let engine = world.engines.at(0)
        await engine.emitWords([word("Once.", 0, 1)])
        async let first: Void = live.finish()
        async let second: Void = live.finish()
        await first
        await second
        let id = live.meta.id
        await waitUntil("ready after double finish") { (try? await world.store.load(id).phase) == .ready }
        XCTAssertEqual(await world.notes.finalizeCalls, 1)
        let transcript = try await world.store.transcript(id)
        XCTAssertEqual(transcript.flatMap(\.words).map(\.text), ["Once."])
    }

    func testDetailLoadRenameAndFocus() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("Hello.", 0, 1, speaker: .slot(0))])
        let meta = try await seed(world, phase: .ready, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1, notesFinalized: true
        ), duration: 1)
        try await world.store.save(LectureNotes(title: "Greeting", revision: 1, coveredThrough: 0), for: meta.id)
        let controller = world.makeController()
        await controller.refresh()
        let detail = try XCTUnwrap(controller.detail(for: meta.id) as? SessionDetail)
        await detail.load()
        XCTAssertEqual(detail.segments.first?.text, "Hello.")
        XCTAssertEqual(detail.notes?.title, "Greeting")
        XCTAssertNotNil(detail.mediaDirectory)
        await detail.rename(to: "Renamed lecture")
        XCTAssertEqual(detail.meta.title, "Renamed lecture")
        let recovery = SessionRecoveryStore.load(from: world.deps.sessionDirectory(meta.id))
        XCTAssertTrue(recovery.userRenamedTitle)
        await detail.focus(on: 0)
        XCTAssertEqual(try await world.store.load(meta.id).focusedSlot, 0)
    }

    func testRefreshRecoversRecordingCrashAtLaunch() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("Back.", 0, 1)])
        let meta = try await seed(world, phase: .recording, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1
        ), duration: 1)
        let controller = world.makeController()
        await controller.refresh()
        XCTAssertEqual(controller.sessions.first?.id, meta.id)
        XCTAssertEqual(controller.sessions.first?.phase, .ready)
    }
}
