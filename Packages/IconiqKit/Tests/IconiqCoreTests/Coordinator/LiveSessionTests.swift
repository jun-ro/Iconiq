import Foundation
import XCTest
@testable import IconiqCore

@MainActor
final class LiveSessionTests: XCTestCase {
    func testHappyPathThroughController() async throws {
        let world = World()
        let controller = world.makeController()
        XCTAssertEqual(controller.preferredEngine, .nemotron)
        try await controller.startSession()
        let live = try XCTUnwrap(controller.live as? LiveSession)
        XCTAssertEqual(live.status, .recording)
        XCTAssertEqual(live.meta.engine, .nemotron)

        let capture = world.captures.at(0)
        let engine = world.engines.at(0)
        let tracker = world.trackers.at(0)

        capture.emit(.level(0.7))
        capture.emitChunk(start: 0, seconds: 2)
        // Frames for slot 0 over 0...2 s, then a settled sentence from it.
        var probs: [Float] = []
        for _ in 0..<200 { probs.append(contentsOf: [0.9, 0.1]) }
        await tracker.emitFrames(SpeakerFrames(firstFrame: 0, slotCount: 2, probabilities: probs))
        await engine.emitWords([word("Photosynthesis", 0, 0.8), word("makes", 0.8, 1.4), word("oxygen.", 1.4, 2.0)])
        capture.emitChunk(start: 2, seconds: 0.1)

        await waitUntil("segment labelled slot 0") { live.segments.first?.words.first?.speaker == .slot(0) }
        XCTAssertEqual(live.level, 0.7, accuracy: 0.001)
        XCTAssertEqual(live.segments.count, 1)
        let id = live.meta.id

        world.writeSafetyFile(id)
        await live.finish()
        XCTAssertTrue(live.isFinished)

        // The finisher (kicked by onFinished) runs notes, media, sync.
        await waitUntil("session ready") { (try? await world.store.load(id).phase) == .ready }
        let meta = try await world.store.load(id)
        XCTAssertEqual(meta.phase, .ready)
        XCTAssertEqual(meta.title, "Cells") // notes title replaces the date title
        let transcript = try await world.store.transcript(id)
        XCTAssertEqual(transcript.flatMap(\.words).map(\.text), ["Photosynthesis", "makes", "oxygen."])
        XCTAssertEqual(transcript.first?.words.first?.speaker, .slot(0))
        let storedNotes = try await world.store.notes(id)
        let notes = try XCTUnwrap(storedNotes)
        XCTAssertEqual(notes.title, "Cells")
        let hoisted1 = await world.notes.finalizeCalls
        XCTAssertEqual(hoisted1, 1)
        let hoisted2 = await world.media.produceCalls
        XCTAssertEqual(hoisted2, 1)
        let hoisted3 = await world.sync.syncNowCalls
        XCTAssertGreaterThanOrEqual(hoisted3, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.safetyURL(id).path), "safety audio deleted once transcript complete")
    }

    func testEngineFailureMidLectureGapFilledLater() async throws {
        let world = World()
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        let capture = world.captures.at(0)
        let engine1 = world.engines.at(0)
        capture.emitChunk(start: 0, seconds: 1)
        await engine1.emitWords([word("First", 0, 0.5), word("sentence.", 0.5, 1.0)])
        await waitUntil("first segment") { live.segments.count == 1 }

        // Engine dies. Recording must not stop and no Apple fallback happens.
        await engine1.failMidStream(SpeechError.engineUnavailable)
        await waitUntil("restarted on a fresh nemotron engine") {
            world.engines.count == 2 && live.speechState == .live
        }
        XCTAssertEqual(world.engines.requestedIDs, [.nemotron, .nemotron])
        XCTAssertEqual(live.status, .recording)
        XCTAssertEqual(live.unfilledGapStart ?? -1, 1.0, accuracy: 0.001)

        // Audio keeps flowing into the new engine; its words are later ones.
        let engine2 = world.engines.at(1)
        capture.emitChunk(start: 2, seconds: 1)
        await engine2.emitWords([word("Third", 2, 2.5), word("sentence.", 2.5, 3.0)])
        await waitUntil("third segment") { live.segments.count == 2 }

        // The gap (1...2 s) exists only in the safety audio.
        world.writeSafetyFile(meta.id)
        world.transcriber.script = [
            word("Second", 1, 1.5), word("missing.", 1.5, 2.0),
            word("Third", 2, 2.5), word("sentence.", 2.5, 3.0),
        ]
        await live.finish()
        let afterFinish = try await world.store.load(meta.id)
        XCTAssertEqual(afterFinish.phase, .needsNotes)

        let finisher = SessionFinisher(deps: world.deps)
        await finisher.continueSession(meta.id)
        let transcript = try await world.store.transcript(meta.id)
        XCTAssertEqual(
            transcript.flatMap(\.words).map(\.text),
            ["First", "sentence.", "Second", "missing.", "Third", "sentence."],
            "gap filled exactly once, no lost or repeated words"
        )
        let recovery = SessionRecoveryStore.load(from: world.deps.sessionDirectory(meta.id))
        XCTAssertTrue(recovery.transcriptComplete)
        XCTAssertTrue(recovery.gaps.allSatisfy(\.filled))
        // Re-running the finisher is a no-op for the transcript.
        await finisher.continueSession(meta.id)
        let again = try await world.store.transcript(meta.id)
        XCTAssertEqual(again, transcript)
    }

    func testRestartAttemptsAreLimitedAndVisible() async throws {
        let world = World()
        world.engines.prepareErrorByIndex = [1: SpeechError.engineUnavailable, 2: SpeechError.engineUnavailable, 3: SpeechError.engineUnavailable]
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        let engine1 = world.engines.at(0)
        await engine1.failMidStream(SpeechError.engineUnavailable)
        await waitUntil("speech failed after limited restarts") {
            if case .failed = live.speechState { return true }
            return false
        }
        XCTAssertEqual(live.status, .recording, "recording never stops because speech failed")
        XCTAssertEqual(world.engines.count, 4, "initial engine plus three restarts")
        await live.discard()
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.deps.sessionDirectory(meta.id).path))
    }

    func testNoModelInstalledStillRecords() async throws {
        let world = World()
        world.engines.prepareError = SpeechError.modelMissing
        let controller = world.makeController()
        try await controller.startSession()
        let live = try XCTUnwrap(controller.live as? LiveSession)
        XCTAssertEqual(live.status, .recording)
        guard case .modelMissing = live.speechState else {
            return XCTFail("expected modelMissing state, got \(live.speechState)")
        }
        XCTAssertEqual(world.engines.requestedIDs, [.nemotron], "never switches to Apple speech by itself")
        let capture = world.captures.at(0)
        capture.emitChunk(start: 0, seconds: 2)
        let id = live.meta.id
        world.writeSafetyFile(id)
        world.transcriber.script = [word("Recorded", 0, 1), word("anyway.", 1, 2)]
        await live.finish()
        await waitUntil("ready after file transcription") { (try? await world.store.load(id).phase) == .ready }
        let transcript = try await world.store.transcript(id)
        XCTAssertEqual(transcript.flatMap(\.words).map(\.text), ["Recorded", "anyway."])
    }

    func testSlowDiarizerDropsBeforeSpeech() async throws {
        let world = World()
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        let capture = world.captures.at(0)
        let engine = world.engines.at(0)
        let tracker = world.trackers.at(0)
        await tracker.closeGate()

        for index in 0..<120 {
            capture.emitChunk(start: Double(index) * 0.1, seconds: 0.1)
        }
        await waitUntil("speech engine keeps receiving chunks") { await engine.fedChunkCount >= 60 }
        let trackerFed = await tracker.fedChunkCount
        XCTAssertLessThanOrEqual(trackerFed, 5, "tracker is the slow consumer, stuck on its first chunks")
        await waitUntil("tracker chunks dropped") { live.droppedTrackerChunkCount > 0 }
        await waitUntil("no speech chunks dropped") { await engine.fedChunkCount >= 100 }
        XCTAssertEqual(live.droppedSpeechChunkCount, 0)

        await tracker.releaseGate()
        await engine.emitWords([word("Still", 11, 11.5), word("works.", 11.5, 12)])
        await waitUntil("words processed despite slow diarizer") { live.segments.count == 1 }
        await live.finish()
    }

    func testRapidToggleKeepsLastPause() async throws {
        let world = World()
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        let capture = world.captures.at(0)
        live.pause()
        live.resume()
        XCTAssertEqual(live.status, .recording)
        live.pause()
        XCTAssertEqual(live.status, .paused)
        await live.finish()
        XCTAssertEqual(capture.pauseCalls, 2)
        XCTAssertEqual(capture.resumeCalls, 0)
    }

    func testInterruptionPauseAndRouteChangeKeepSampleTime() async throws {
        let world = World()
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        let capture = world.captures.at(0)

        capture.emitChunk(start: 0, seconds: 1)
        await waitUntil("elapsed 1s") { live.elapsed == 1 }
        capture.emit(.interrupted)
        await waitUntil("interrupted") { live.status == .interrupted }
        capture.emit(.resumed)
        await waitUntil("recording again") { live.status == .recording }

        live.pause()
        await waitUntil("paused") { live.status == .paused }
        live.resume()
        await waitUntil("resumed after pause") { live.status == .recording }

        capture.emit(.routeChanged("bluetooth-headphones"))
        // Sample time excludes pauses: the next chunk starts where the last
        // one ended, whatever the wall clock did in between.
        capture.emitChunk(start: 1, seconds: 1)
        await waitUntil("elapsed 2s of samples") { live.elapsed == 2 }
        XCTAssertEqual(live.lastRouteChange, "bluetooth-headphones")
        await live.finish()
        XCTAssertEqual(live.meta.duration, 2, accuracy: 0.001)
    }

    func testThermalSuspendsDiarizationThenSpeechWithHysteresis() async throws {
        let world = World()
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        let engine1 = world.engines.at(0)
        live.focus(on: 0)
        await waitUntil("focus active") { live.speakerFocus == .active }

        world.thermal.send(.serious)
        await waitUntil("diarization suspended") { live.speakerFocus == .suspended }
        XCTAssertEqual(live.speechState, .live, "speech continues when diarization suspends")
        await engine1.emitWords([word("During", 0, 0.5), word("heat.", 0.5, 1)])
        await waitUntil("words still processed") { live.segments.count == 1 }

        world.thermal.send(.critical)
        await waitUntil("speech suspended last") {
            if case .suspendedThermal = live.speechState { return true }
            return false
        }
        // One cooler reading is not enough (hysteresis).
        world.thermal.send(.nominal)
        for _ in 0..<50 { await Task.yield() }
        if case .suspendedThermal = live.speechState {} else {
            XCTFail("speech resumed after a single cooler reading")
        }
        world.thermal.send(.fair)
        await waitUntil("speech and diarization resumed") {
            live.speechState == .live && live.speakerFocus == .active
        }
        XCTAssertGreaterThan(world.engines.count, 1)
        live.focus(on: nil)
        await live.finish()
    }

    func testVoiceLockRequiresFreshUnambiguousSpeech() {
        func frames(_ start: Int, _ count: Int, _ a: Float, _ b: Float) -> SpeakerFrames {
            SpeakerFrames(firstFrame: start, slotCount: 2,
                          probabilities: Array(repeating: [a, b], count: count).flatMap { $0 })
        }
        var lock = VoiceLock(start: 5)
        XCTAssertNil(lock.consume(frames(0, 500, 0.99, 0)))
        XCTAssertNil(lock.consume(frames(500, 300, 0, 0)))
        XCTAssertNil(lock.consume(frames(800, 200, 0.95, 0)))
        XCTAssertNil(lock.consume(frames(800, 200, 0.95, 0)))
        // Sustained overlap leaves less than three seconds of clean audio in five.
        XCTAssertNil(lock.consume(frames(1000, 210, 0.9, 0.8)))
        XCTAssertNil(lock.consume(frames(1210, 200, 0.95, 0)))
        XCTAssertNil(lock.consume(frames(1410, 299, 0.1, 0.9)))
        XCTAssertEqual(lock.consume(frames(1709, 1, 0.1, 0.9)), 1)
    }

    func testVoiceLockToleratesPausesAndExcludesOtherSpeakers() {
        var lock = VoiceLock(start: 0)
        func frames(_ start: Int, _ count: Int, _ a: Float, _ b: Float) -> SpeakerFrames {
            SpeakerFrames(firstFrame: start, slotCount: 2,
                          probabilities: Array(repeating: [a, b], count: count).flatMap { $0 })
        }
        XCTAssertNil(lock.consume(frames(0, 150, 0.9, 0.1)))
        XCTAssertNil(lock.consume(frames(150, 120, 0, 0)))
        XCTAssertNil(lock.consume(frames(270, 10, 0.9, 0.8)))
        XCTAssertNil(lock.consume(frames(280, 30, 0.1, 0.95)))
        XCTAssertNil(lock.consume(frames(310, 149, 0.9, 0.1)))
        XCTAssertEqual(lock.consume(frames(459, 1, 0.9, 0.1)), 0)
        XCTAssertEqual(lock.cleanFrames, Array(0..<150) + Array(310..<460))

        var mixed = VoiceLock(start: 0)
        XCTAssertNil(mixed.consume(frames(0, 150, 0.9, 0)))
        XCTAssertNil(mixed.consume(frames(150, 100, 0, 0.9)))
        XCTAssertNil(mixed.consume(frames(250, 150, 0.9, 0)))
    }

    func testManualVoiceLockCanCancelAndRememberWithoutTranscript() async throws {
        let world = World()
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        let tracker = world.trackers.at(0)
        let capture = world.captures.at(0)
        live.startVoiceLock()
        XCTAssertEqual(live.voiceLockProgress, 0)
        live.cancelVoiceLock()
        capture.emitChunk(start: 0, seconds: 3)
        await waitUntil("first speaker") { live.elapsed == 3 }
        await tracker.emitFrames(SpeakerFrames(firstFrame: 0, slotCount: 1,
                                                probabilities: Array(repeating: 0.9, count: 300)))
        await waitUntil("tracked") { live.activeSlot == 0 }
        XCTAssertNil(live.meta.focusedSlot)
        XCTAssertTrue(live.addedVoiceSlots.isEmpty)

        live.startVoiceLock()
        capture.emitChunk(start: 3, seconds: 3)
        await waitUntil("second speaker") { live.elapsed == 6 }
        await tracker.emitFrames(SpeakerFrames(firstFrame: 300, slotCount: 2,
            probabilities: Array(repeating: [Float(0), 0.95], count: 300).flatMap { $0 }))
        await waitUntil("manual focus") { live.meta.focusedSlot == 1 }
        XCTAssertEqual(live.addedVoiceSlots, [1])
        XCTAssertNil(live.voiceLockProgress)
        live.rename(slot: 1, to: "Teacher")
        try await live.rememberVoice(slot: 1)
        let voices = try await world.store.voices()
        XCTAssertEqual(voices.first?.name, "Teacher")
        live.startVoiceLock()
        live.pause()
        XCTAssertNil(live.voiceLockProgress)
        await live.finish()
    }

    func testVoiceSuggestionAskedOnceAndRememberVoice() async throws {
        let world = World()
        try await world.store.save([VoiceProfile(name: "Dr A", embedding: [1, 0])])
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        let capture = world.captures.at(0)
        let engine = world.engines.at(0)

        // 4 seconds of contiguous audio, then 4 seconds of slot-0 speech.
        capture.emitChunk(start: 0, seconds: 4)
        await engine.emitWords([
            word("alpha", 0, 1, speaker: .slot(0)),
            word("bravo", 1, 2, speaker: .slot(0)),
            word("charlie", 2, 3, speaker: .slot(0)),
            word("delta.", 3, 4, speaker: .slot(0)),
        ])
        await waitUntil("voice suggested") { live.suggestion != nil }
        XCTAssertEqual(live.suggestion?.slot, 0)
        XCTAssertEqual(live.suggestion?.voice.name, "Dr A")

        live.answerSuggestion(accept: false)
        XCTAssertNil(live.suggestion)
        capture.emitChunk(start: 4, seconds: 4)
        await engine.emitWords([
            word("echo", 4, 5, speaker: .slot(0)),
            word("foxtrot.", 5, 6, speaker: .slot(0)),
        ])
        for _ in 0..<200 { await Task.yield() }
        XCTAssertNil(live.suggestion, "asked once per slot")

        // rememberVoice needs 3 s of clean speech for that slot.
        do {
            try await live.rememberVoice(slot: 1)
            XCTFail("expected notEnoughCleanSpeech for slot 1")
        } catch CoordinatorError.notEnoughCleanSpeech {
        }
        try await live.rememberVoice(slot: 0)
        let voices = try await world.store.voices()
        XCTAssertEqual(voices.count, 2)
        XCTAssertNotNil(live.meta.speakers.first(where: { $0.slot == 0 })?.voiceID)
        await live.finish()
    }

    func testSettledWordsReachDiskWithinFiveSecondsWithoutNewWords() async throws {
        let world = World()
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        let capture = world.captures.at(0)
        let engine = world.engines.at(0)
        capture.emitChunk(start: 0, seconds: 6)
        // No sentence end: segment stays open in the builder.
        await engine.emitWords([word("unfinished", 0, 1), word("thought", 1, 2)])
        await waitUntil("elapsed reaches 6s of samples") { live.elapsed == 6 }
        // Words keep arriving; the 5-second flush is driven by session time.
        capture.emitChunk(start: 6, seconds: 1)
        await engine.emitWords([word("continues", 6, 6.5)])
        await waitUntil("flushed to disk by age") {
            let stored = (try? await world.store.transcript(meta.id)) ?? []
            return stored.flatMap(\.words).map(\.text) == ["unfinished", "thought"]
        }
        await live.finish()
    }

    func testFinishTranscribesAudioStillInTheQueue() async throws {
        let world = World()
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        let engine = world.engines.at(0)
        await engine.echoChunks()
        for index in 0..<100 { world.captures.at(0).emitChunk(start: Double(index) * 0.1) }
        await live.finish()

        let fed = await engine.fedChunkCount
        let late = await engine.fedAfterFinish
        XCTAssertEqual(fed, 100)
        XCTAssertEqual(late, 0)
        let transcript = try await world.store.transcript(meta.id)
        XCTAssertEqual(transcript.flatMap(\.words).count, 100)
        let recovery = SessionRecoveryStore.load(from: world.deps.sessionDirectory(meta.id))
        XCTAssertTrue(recovery.transcriptComplete)
        XCTAssertTrue(recovery.gaps.isEmpty, "\(recovery.gaps)")
    }

    func testAudioRecordedWhileTheModelLoadsIsTranscribed() async throws {
        let world = World()
        let engine = FakeEngine(id: .nemotron)
        await engine.closePrepareGate()
        await engine.echoChunks()
        world.engines.firstEngine = engine
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        let starting = Task { try await live.start() }
        await waitUntil("recording before the model is ready") { live.status == .recording }
        for index in 0..<20 { world.captures.at(0).emitChunk(start: Double(index) * 0.1) }
        await waitUntil("audio captured") { live.elapsed > 1.9 }
        await engine.releasePrepareGate()
        try await starting.value
        await live.finish()
        let transcript = try await world.store.transcript(meta.id)
        XCTAssertEqual(transcript.flatMap(\.words).count, 20)
    }

    func testRecoveryIsIncompleteWhileRecording() async throws {
        let world = World()
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        let during = SessionRecoveryStore.load(from: world.deps.sessionDirectory(meta.id))
        XCTAssertFalse(during.transcriptComplete, "a crash now must lead to a check of the audio")
        await live.finish()
        let after = SessionRecoveryStore.load(from: world.deps.sessionDirectory(meta.id))
        XCTAssertTrue(after.transcriptComplete)
    }

    func testLiveNotesAreSavedAndHearAboutSpeakers() async throws {
        let world = World()
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        await waitUntil("notes started") { await world.notes.hasStarted }
        await world.notes.emit(.notes(LectureNotes(title: "Draft", revision: 1)))
        await waitUntil("live notes on disk") {
            (try? await world.store.notes(meta.id))?.title == "Draft"
        }

        // Words settle first; who said them is known a little later.
        await world.engines.at(0).emitWords([word("Hello", 0, 1), word("class.", 1, 2)])
        await waitUntil("segment") { live.segments.count == 1 }
        var probabilities: [Float] = []
        for _ in 0..<400 { probabilities.append(contentsOf: [0.9, 0.1]) }
        await world.trackers.at(0).emitFrames(SpeakerFrames(firstFrame: 0, slotCount: 2, probabilities: probabilities))
        await waitUntil("notes hear the speaker") { await world.notes.latestSpeaker[0] == .slot(0) }
        await live.finish()
    }

    func testCoolingDownKeepsTheSameSpeakerTracker() async throws {
        let world = World()
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        world.thermal.send(.serious)
        await waitUntil("suspended") { live.speakerFocus == .suspended }
        world.thermal.send(.fair)
        world.thermal.send(.fair)
        await waitUntil("resumed") { live.speakerFocus == .listening }
        XCTAssertEqual(world.trackers.count, 1, "a new tracker would number the voices again")
        await live.finish()
    }

    func testDiscardStopsEverythingAndFolderStaysGone() async throws {
        let world = World()
        let meta = SessionMeta(title: "Lecture", engine: .nemotron)
        _ = try await world.saveSession(meta)
        let live = world.makeLiveSession(meta: meta)
        try await live.start()
        let capture = world.captures.at(0)
        let engine = world.engines.at(0)
        capture.emitChunk(start: 0, seconds: 1)
        await engine.emitWords([word("Keep", 0, 0.5), word("me.", 0.5, 1)])
        await waitUntil("segment saved") { live.segments.count == 1 }

        await live.discard()
        let directory = world.deps.sessionDirectory(meta.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        // Late events after discard must not resurrect the folder.
        await engine.emitWords([word("Zombie", 1, 1.5)])
        capture.emitChunk(start: 1, seconds: 1)
        for _ in 0..<200 { await Task.yield() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let hoisted4 = try await world.store.list().count
        XCTAssertEqual(hoisted4, 0)
    }
}
