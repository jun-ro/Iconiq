import Foundation
import XCTest
@testable import IconiqCore

@MainActor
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
        let hoisted1 = await world.notes.finalizeCalls
        XCTAssertEqual(hoisted1, 1)
        let hoisted2 = await world.media.produceCalls
        XCTAssertEqual(hoisted2, 1)
        let hoisted3 = await world.sync.syncNowCalls
        XCTAssertGreaterThanOrEqual(hoisted3, 1)
    }

    func testCrashAfterNotesSavedDoesNotRepeatFinalize() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("Done.", 0, 1)])
        let meta = try await seed(world, phase: .needsNotes, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1, notesFinalized: true
        ), duration: 1)
        try await world.store.save(LectureNotes(title: "Saved", revision: 1, coveredThrough: 0), for: meta.id)

        let finisher = SessionFinisher(deps: world.deps)
        await finisher.continueSession(meta.id)

        let hoisted4 = await world.notes.finalizeCalls
        XCTAssertEqual(hoisted4, 0, "notes already saved before the crash")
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
        let hoisted5 = await world.notes.finalizeCalls
        XCTAssertEqual(hoisted5, 0)
        let hoisted6 = await world.media.produceCalls
        XCTAssertEqual(hoisted6, 1)
        let hoisted7 = try await world.store.load(meta.id).phase
        XCTAssertEqual(hoisted7, .ready)
    }

    func testRecordingPreemptsVideoAndResumesAfterward() async throws {
        let world = World()
        let meta = try await seed(world, phase: .needsMedia,
            segments: [TranscriptSegment(id: 0, words: [word("Done.", 0, 1)])],
            recovery: SessionRecovery(transcriptComplete: true, lastSettledEnd: 1,
                                      duration: 1, notesFinalized: true), duration: 1)
        let finisher = SessionFinisher(deps: world.deps)
        let lecture = UUID()
        await world.media.holdNextVideo()
        let job = Task { await finisher.continueSession(meta.id, forceMedia: true) }
        await waitUntil("video started") {
            if case .planning = await finisher.mediaStage(for: meta.id) { return true }
            return false
        }
        let planning = await finisher.currentActivity
        XCTAssertEqual(planning, .planning)
        await finisher.beginRecording(lecture)
        await job.value
        let paused = await finisher.currentActivity
        XCTAssertNil(paused)
        let cancelled = await world.media.cancelledIDs
        XCTAssertEqual(cancelled, [meta.id])
        await finisher.continueSession(meta.id, forceMedia: true)
        let attempts = await world.media.produceCalls
        XCTAssertEqual(attempts, 1)
        await finisher.endRecording(lecture)
        await waitUntil("video resumed") { (try? await world.store.load(meta.id).phase) == .ready }
        let total = await world.media.produceCalls
        XCTAssertEqual(total, 2)
    }

    func testAutoMakeMediaOffWaitsUntilForced() async throws {
        let world = World(clean: true)
        let seg = TranscriptSegment(id: 0, words: [word("Done.", 0, 1)])
        let meta = try await seed(world, phase: .needsMedia, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1, notesFinalized: true
        ), duration: 1)
        let finisher = SessionFinisher(deps: world.deps)
        await finisher.continueSession(meta.id)
        let hoisted8 = await world.media.produceCalls
        XCTAssertEqual(hoisted8, 0)
        let hoisted9 = try await world.store.load(meta.id).phase
        XCTAssertEqual(hoisted9, .needsMedia)
        await finisher.continueSession(meta.id, forceMedia: true)
        let hoisted10 = await world.media.produceCalls
        XCTAssertEqual(hoisted10, 1)
        let hoisted11 = try await world.store.load(meta.id).phase
        XCTAssertEqual(hoisted11, .ready)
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
        let hoisted12 = try await world.store.load(meta.id).phase
        XCTAssertEqual(hoisted12, .ready)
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
        let activity = await finisher.currentActivity
        XCTAssertEqual(activity, .notes)
        // "Kill" the run: cancel, then let the gated call observe cancellation.
        let cancelling = Task { await finisher.cancel(meta.id) }
        for _ in 0..<100 { await Task.yield() }
        await world.notes.releaseGate()
        await cancelling.value
        _ = await task.value
        let hoisted13 = try await world.store.load(meta.id).phase
        XCTAssertEqual(hoisted13, .needsNotes)
        // Relaunch: a fresh finisher completes the notes pass.
        let relaunched = SessionFinisher(deps: world.deps)
        await relaunched.continueSession(meta.id)
        let hoisted14 = try await world.store.load(meta.id).phase
        XCTAssertEqual(hoisted14, .ready)
        let hoisted15 = await world.notes.finalizeCalls
        XCTAssertGreaterThanOrEqual(hoisted15, 2)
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
        let hoisted16 = try await world.store.load(meta.id).phase
        XCTAssertEqual(hoisted16, .needsNotes)
        let transcript = try await world.store.transcript(meta.id)
        XCTAssertEqual(transcript.flatMap(\.words).map(\.text), ["Usable."])

        await world.notes.setFinalizeError(nil)
        await finisher.continueSession(meta.id)
        let hoisted17 = try await world.store.load(meta.id).phase
        XCTAssertEqual(hoisted17, .ready)
    }

    func testNoAPIKeyWaitsInNeedsNotes() async throws {
        let world = World(hasKey: false)
        let seg = TranscriptSegment(id: 0, words: [word("Silent.", 0, 1)])
        let meta = try await seed(world, phase: .needsNotes, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1
        ), duration: 1)
        let finisher = SessionFinisher(deps: world.deps)
        await finisher.continueSession(meta.id)
        let hoisted18 = await world.notes.finalizeCalls
        XCTAssertEqual(hoisted18, 0, "no key means no final pass attempted")
        let hoisted19 = try await world.store.load(meta.id).phase
        XCTAssertEqual(hoisted19, .needsNotes)
        let hoisted20 = try await world.store.transcript(meta.id).first?.text
        XCTAssertEqual(hoisted20, "Silent.")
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
        let hoisted21 = try await world.store.load(meta.id).phase
        XCTAssertEqual(hoisted21, .ready)
        XCTAssertTrue(FileManager.default.fileExists(atPath: world.safetyURL(meta.id).path), "keepAudio keeps the safety file")
    }

    func testMissingSafetyAudioStillGetsNotes() async throws {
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
        let hoisted22 = try await world.store.load(meta.id).phase
        XCTAssertEqual(hoisted22, .ready, "the audio will not come back, so waiting helps nobody")
        let recovery = SessionRecoveryStore.load(from: world.deps.sessionDirectory(meta.id))
        XCTAssertEqual(recovery.gaps.map(\.filled), [false], "the gap stays on record")
        let hoisted23 = try await world.store.transcript(meta.id).flatMap(\.words).map(\.text)
        XCTAssertEqual(hoisted23, ["First."])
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
        let hoisted24 = try await world.store.load(meta.id).title
        XCTAssertEqual(hoisted24, "My own title")
    }

    // MARK: - AppController

    func testSettingsPersistAndDefaultEngineIsNemotron() async {
        let world = World()
        let controller = world.makeController()
        XCTAssertEqual(controller.preferredEngine, .nemotron)
        XCTAssertTrue(controller.autoMakeMedia)
        XCTAssertTrue(controller.cleanupEnabled, "speech cleanup is on until the user turns it off")
        XCTAssertFalse(controller.keepAudio)
        controller.preferredEngine = .apple
        controller.cleanupEnabled = false
        controller.keepAudio = true
        controller.autoMakeMedia = false
        let again = world.makeController()
        XCTAssertEqual(again.preferredEngine, .apple)
        XCTAssertFalse(again.cleanupEnabled)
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
        let hoisted25 = try await world.store.list().count
        XCTAssertEqual(hoisted25, 0)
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
        let hoisted26 = await world.notes.finalizeCalls
        XCTAssertEqual(hoisted26, 1)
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
        let hoisted27 = try await world.store.load(meta.id).focusedSlot
        XCTAssertEqual(hoisted27, 0)
    }

    func testRefreshRecoversRecordingCrashAtLaunch() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("Back.", 0, 1)])
        let meta = try await seed(world, phase: .recording, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1
        ), duration: 1)
        let controller = world.makeController()
        await controller.refresh()
        XCTAssertEqual(controller.sessions.first?.id, meta.id, "listed before recovery ends")
        await waitUntil("recovered") { controller.sessions.first?.phase == .ready }
    }

    func testCrashRereadsAudioAfterLastSavedWord() async throws {
        let world = World()
        // Five seconds of words were heard but not written before the crash.
        let seg = TranscriptSegment(id: 0, words: [word("Saved.", 0, 1)])
        let meta = try await seed(world, phase: .recording, segments: [seg], recovery: SessionRecovery(
            lastSettledEnd: 5, duration: 5
        ), duration: 0)
        world.transcriber.script = [word("Saved.", 0, 1), word("Heard", 2, 3), word("only.", 4, 5), word("Later.", 7, 8)]
        await SessionFinisher(deps: world.deps).recoverAtLaunch()
        let transcript = try await world.store.transcript(meta.id)
        XCTAssertEqual(transcript.flatMap(\.words).map(\.text), ["Saved.", "Heard", "only.", "Later."])
    }

    func testRecoveredTextKeepsIdsThatNotesCite() async throws {
        let world = World()
        let first = TranscriptSegment(id: 0, words: [word("One.", 0, 1)])
        let third = TranscriptSegment(id: 1, words: [word("Three.", 2, 3)])
        let meta = try await seed(world, phase: .needsNotes, segments: [first, third], recovery: SessionRecovery(
            gaps: [SessionRecovery.Gap(start: 1, end: 2)], lastSettledEnd: 3, duration: 3
        ), duration: 3)
        world.transcriber.script = [word("Two.", 1, 2), word("Three", 2.1, 3)]
        await SessionFinisher(deps: world.deps).continueSession(meta.id)
        let transcript = try await world.store.transcript(meta.id)
        XCTAssertEqual(transcript.map(\.text), ["One.", "Two.", "Three."], "spoken order, nothing past the gap")
        XCTAssertEqual(transcript.map(\.id), [0, 2, 1])
    }

    func testUnreadableAudioStopsBlockingNotesButIsKept() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("First.", 0, 1)])
        let meta = try await seed(world, phase: .needsNotes, segments: [seg], recovery: SessionRecovery(
            gaps: [SessionRecovery.Gap(start: 1, end: 2)], lastSettledEnd: 1, duration: 2
        ), duration: 2)
        world.transcriber.error = SpeechError.modelFailed("bad audio")
        let finisher = SessionFinisher(deps: world.deps)
        for _ in 0..<2 { await finisher.continueSession(meta.id) }
        let waiting = try await world.store.load(meta.id).phase
        XCTAssertEqual(waiting, .needsNotes)
        await finisher.continueSession(meta.id)
        let done = try await world.store.load(meta.id).phase
        XCTAssertEqual(done, .ready)
        XCTAssertTrue(FileManager.default.fileExists(atPath: world.safetyURL(meta.id).path))
    }

    func testRenameDuringFinalNotesSurvives() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("Done.", 0, 1)])
        let meta = try await seed(world, phase: .needsNotes, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1
        ), duration: 1)
        await world.notes.closeGate()
        let detail = SessionDetail(deps: world.deps, finisher: world.finisher, meta: meta)
        let finisher = world.finisher
        let task = Task { await finisher.continueSession(meta.id) }
        await waitUntil("finalize entered") { await world.notes.finalizeCalls == 1 }
        await detail.rename(to: "Mine")
        await world.notes.releaseGate()
        await task.value
        let loaded = try await world.store.load(meta.id)
        XCTAssertEqual(loaded.title, "Mine")
        XCTAssertEqual(loaded.phase, .ready)
    }

    func testDetailShowsWhyNotesFailedAndFollowsMedia() async throws {
        let world = World()
        let seg = TranscriptSegment(id: 0, words: [word("Done.", 0, 1)])
        let meta = try await seed(world, phase: .needsNotes, segments: [seg], recovery: SessionRecovery(
            transcriptComplete: true, lastSettledEnd: 1, duration: 1
        ), duration: 1)
        await world.notes.setFinalizeError(LLMError.refused("No lectures."))
        let detail = SessionDetail(deps: world.deps, finisher: world.finisher, meta: meta)
        await detail.load()
        await detail.retryNotes()
        XCTAssertEqual(detail.notesStatus, .failed(.refused("No lectures.")))
        await world.notes.setFinalizeError(nil)
        await detail.retryNotes()
        XCTAssertEqual(detail.notesStatus, .idle)
        await waitUntil("media result shown") {
            if case .finished = detail.media { return true }
            return false
        }

        // A later launch has no memory of the run but still finds the video.
        let relaunched = SessionDetail(deps: world.deps, finisher: SessionFinisher(deps: world.deps), meta: meta)
        await relaunched.load()
        guard case .finished = relaunched.media else {
            return XCTFail("expected media after relaunch, got \(String(describing: relaunched.media))")
        }
    }

    func testDiscardingFromTheLiveScreenAllowsANewSession() async throws {
        let world = World()
        let controller = world.makeController()
        try await controller.startSession()
        await controller.live?.discard()
        await waitUntil("live session cleared") { controller.live == nil }
        XCTAssertTrue(controller.sessions.isEmpty)
        try await controller.startSession()
        XCTAssertNotNil(controller.live)
        await controller.live?.discard()
    }

    func testRecoveryNeverTouchesTheLiveSession() async throws {
        let world = World()
        let controller = world.makeController()
        try await controller.startSession()
        let id = try XCTUnwrap(controller.live?.meta.id)
        await world.finisher.recoverAtLaunch()
        let phase = try await world.store.load(id).phase
        XCTAssertEqual(phase, .recording)
        await controller.live?.discard()
    }
}
