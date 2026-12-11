import AVFoundation
import FluidAudio
import Foundation
import XCTest
@testable import IconiqSpeech
import IconiqCore

final class AudioMathTests: XCTestCase {
    func testLevelSilenceIsZero() {
        XCTAssertEqual(AudioMath.level(for: [0, 0, 0]), 0, accuracy: 0.0001)
    }

    func testLevelFullScaleSine() {
        var samples: [Float] = []
        for index in 0..<1600 {
            samples.append(sin(2 * .pi * 440 * Float(index) / 16000))
        }
        let level = AudioMath.level(for: samples)
        XCTAssertTrue(level > 0.65 && level < 0.76, "level was \(level)")
    }

    func testLevelClamps() {
        XCTAssertEqual(AudioMath.level(for: [10, -10]), 1, accuracy: 0.0001)
        XCTAssertEqual(AudioMath.level(for: []), 0)
    }
}

final class SampleClockTests: XCTestCase {
    func testCountsOnlyRecordedSamples() {
        var clock = SampleClock()
        XCTAssertEqual(clock.takeStart(count: 1600), 0)
        // Pause: no samples are taken, the clock does not move.
        XCTAssertEqual(clock.takeStart(count: 1600), 1600)
        XCTAssertEqual(clock.nextSample, 3200)
        XCTAssertEqual(clock.elapsedSeconds, 0.2, accuracy: 0.0001)
    }

    func testNegativeCountIsIgnored() {
        var clock = SampleClock()
        XCTAssertEqual(clock.takeStart(count: -5), 0)
        XCTAssertEqual(clock.nextSample, 0)
    }
}

final class Mono16kConverterTests: XCTestCase {
    func testStereo48kSineBecomes16kMono() throws {
        let inputFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let frames = 4800 // 100 ms
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let left = try XCTUnwrap(buffer.floatChannelData)[0]
        let right = try XCTUnwrap(buffer.floatChannelData)[1]
        for index in 0..<frames {
            let value = sin(2 * .pi * 440 * Float(index) / 48_000)
            left[index] = value
            right[index] = value
        }
        let converted = Mono16kConverter().convert(buffer)
        // The resampler keeps a few samples back for the next buffer.
        XCTAssertEqual(Double(converted.count), 1600, accuracy: 400)
        XCTAssertTrue(AudioMath.level(for: converted) > 0.5)
    }

    func testConvertsEveryBufferOfALongRecording() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let converter = Mono16kConverter()
        var total = 0
        var lastLevel: Float = 0
        for block in 0..<200 {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
            buffer.frameLength = 4800
            let channel = try XCTUnwrap(buffer.floatChannelData)[0]
            for index in 0..<4800 {
                channel[index] = sin(2 * .pi * 440 * Float(block * 4800 + index) / 48_000)
            }
            let samples = converter.convert(buffer)
            total += samples.count
            lastLevel = AudioMath.level(for: samples)
        }
        // The resampler always holds back about 25 ms. Over 200 buffers any
        // loss per buffer would add up to far more.
        XCTAssertEqual(Double(total), 320_000, accuracy: 600, "20 s in, 20 s out")
        XCTAssertGreaterThan(lastLevel, 0.5)
    }

    func testDisplayLevelMovesForFarSpeech() {
        XCTAssertEqual(AudioMath.displayLevel(for: [0, 0]), 0)
        XCTAssertGreaterThan(AudioMath.displayLevel(for: [0.01, -0.01]), 0.3)
        XCTAssertEqual(AudioMath.displayLevel(for: [0.5, -0.5]), 1)
    }

    func testEmptyBuffer() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16))
        XCTAssertTrue(Mono16kConverter().convert(buffer).isEmpty)
    }
}

// MARK: - Nemotron rollover (fake backend)

actor FakeNemotronBackend: NemotronSegmentBackend {
    private var segments: [[SegmentWord]]
    private var segmentIndex = 0
    private var fedSeconds: TimeInterval = 0
    private(set) var resetCount = 0
    private(set) var released = false

    init(segments: [[SegmentWord]]) {
        self.segments = segments
    }

    private var current: [SegmentWord] {
        segmentIndex < segments.count ? segments[segmentIndex] : []
    }

    func process(samples: [Float]) async throws {
        fedSeconds += Double(samples.count) / Double(AudioChunk.sampleRate)
    }

    func liveWords() async throws -> [SegmentWord] {
        // Preview words that end shortly after the fed position, like a
        // live decoder that is slightly ahead of the audio clock.
        current.filter { $0.end <= fedSeconds + 0.3 }
    }

    func finishSegment() async throws -> [SegmentWord] { current }

    private var didInitialReset = false

    func resetSegment() async throws {
        resetCount += 1
        // The engine resets once at start; only later resets (rollovers)
        // advance to the next scripted segment.
        if didInitialReset {
            segmentIndex += 1
        } else {
            didInitialReset = true
        }
        fedSeconds = 0
    }

    func release() async {
        released = true
    }
}

final class NemotronRolloverControllerTests: XCTestCase {
    private func word(_ text: String, _ start: Double, _ end: Double) -> SegmentWord {
        SegmentWord(text: text, start: start, end: end)
    }

    func testNoRolloverBeforeThreeMinutesAtPause() {
        let config = RolloverConfig(pauseRolloverSeconds: 180, maximumSeconds: 300)
        XCTAssertFalse(NemotronRolloverController.shouldRollover(segmentSeconds: 179, isPause: true, config: config))
        XCTAssertFalse(NemotronRolloverController.shouldRollover(segmentSeconds: 200, isPause: false, config: config))
        XCTAssertTrue(NemotronRolloverController.shouldRollover(segmentSeconds: 180, isPause: true, config: config))
        XCTAssertTrue(NemotronRolloverController.shouldRollover(segmentSeconds: 300, isPause: false, config: config))
    }

    func testSettlingKeepsTailVolatileAndNeverRepeats() {
        var controller = NemotronRolloverController(config: RolloverConfig(settlingTailCount: 2))
        let first = [word("one", 0, 0.2), word("two", 0.3, 0.5), word("three", 0.6, 0.8)]
        _ = controller.update(liveWords: first, isPause: false)
        let second = controller.update(liveWords: first, isPause: false)
        // Only words outside the 2-word tail settle, and only once stable.
        XCTAssertEqual(second.settledWords.map(\.text), ["one"])
        XCTAssertEqual(second.partialText, "two three")

        let again = controller.update(liveWords: first, isPause: false)
        XCTAssertTrue(again.settledWords.isEmpty)
        XCTAssertEqual(controller.settledCount, 1)
    }

    func testChangedTailDoesNotSettleEarly() {
        var controller = NemotronRolloverController(config: RolloverConfig(settlingTailCount: 1))
        let v1 = [word("hello", 0, 0.2), word("word", 0.3, 0.5)]
        _ = controller.update(liveWords: v1, isPause: false)
        let changed = [word("hello", 0, 0.2), word("world", 0.3, 0.6)]
        let update = controller.update(liveWords: changed, isPause: false)
        XCTAssertEqual(update.settledWords.map(\.text), ["hello"])
        XCTAssertEqual(update.partialText, "world")
    }

    func testFinishEmitsRestWithOffsetAndNoRepeatAcrossRollover() {
        var controller = NemotronRolloverController(config: RolloverConfig(settlingTailCount: 1))
        controller.feed(samples: [Float](repeating: 0, count: 16_000)) // 1 s
        let seg1 = [word("a", 0.1, 0.3), word("b", 0.4, 0.6)]
        _ = controller.update(liveWords: seg1, isPause: false)
        let settled = controller.update(liveWords: seg1, isPause: false)
        XCTAssertEqual(settled.settledWords.map(\.text), ["a"])

        let rest = controller.finishSegment(words: seg1)
        XCTAssertEqual(rest.map(\.text), ["b"])
        XCTAssertEqual(rest.first?.start ?? -1, 0.4, accuracy: 0.0001)

        controller.beginNextSegment()
        XCTAssertEqual(controller.offsetSeconds, 1.0, accuracy: 0.0001)
        let seg2 = [word("c", 0.2, 0.4)]
        let remaining = controller.finishSegment(words: seg2)
        XCTAssertEqual(remaining.map(\.text), ["c"])
        XCTAssertEqual(remaining.first?.start ?? -1, 1.2, accuracy: 0.0001)
    }
}

final class NemotronEngineWithFakeBackendTests: XCTestCase {
    func testRolloverLosesAndRepeatsNothing() async throws {
        let backend = FakeNemotronBackend(segments: [
            [SegmentWord(text: "one", start: 0.1, end: 0.3),
             SegmentWord(text: "two", start: 0.4, end: 0.6),
             SegmentWord(text: "three", start: 1.0, end: 1.2)],
            [SegmentWord(text: "four", start: 0.5, end: 0.7)],
        ])
        let engine = NemotronSpeechEngine(
            backend: backend,
            config: RolloverConfig(pauseRolloverSeconds: 1.0, maximumSeconds: 60, settlingTailCount: 2, quietThreshold: 0.005))
        try await engine.prepare()
        let stream = try await engine.start(locale: Locale(identifier: "en_US"))

        let collector = Task { () -> [TranscriptWord] in
            var words: [TranscriptWord] = []
            do {
                for try await event in stream {
                    if case .words(let batch) = event { words.append(contentsOf: batch) }
                }
            } catch {
                XCTFail("stream error: \(error)")
            }
            return words
        }

        let silence = [Float](repeating: 0, count: 8000) // 0.5 s, quiet => pause
        for index in 0..<2 {
            // 1.0 s into segment 1 (pause rollover threshold).
            try await engine.feed(AudioChunk(samples: silence, startSample: Int64(index * 8000)))
        }
        // Rollover must have happened by now inside feed; feed segment 2.
        try await engine.feed(AudioChunk(samples: silence, startSample: 16_000))
        try await engine.feed(AudioChunk(samples: silence, startSample: 24_000))
        try await engine.finish()

        let words = await collector.value
        XCTAssertEqual(words.map(\.text), ["one", "two", "three", "four"])
        let expectedStarts = [0.1, 0.4, 1.0, 1.5]
        XCTAssertEqual(words.count, expectedStarts.count)
        for (word, expected) in zip(words, expectedStarts) {
            XCTAssertEqual(word.start, expected, accuracy: 0.0001)
        }
        let resets = await backend.resetCount
        XCTAssertGreaterThanOrEqual(resets, 2) // start reset + rollover reset (+finish)
        let released = await backend.released
        XCTAssertTrue(released, "finish must release the loaded model")
    }

    private func starts(feeding chunks: [AudioChunk], segments: [[SegmentWord]]) async throws -> [TimeInterval] {
        let engine = NemotronSpeechEngine(backend: FakeNemotronBackend(segments: segments))
        let stream = try await engine.start(locale: Locale(identifier: "de_DE"))
        for chunk in chunks { try await engine.feed(chunk) }
        try await engine.finish()
        var words: [TranscriptWord] = []
        for try await event in stream {
            if case .words(let batch) = event { words += batch }
        }
        return words.map(\.start)
    }

    func testEngineStartedMidLectureUsesSessionTime() async throws {
        let second = [Float](repeating: 0.1, count: 16_000)
        let result = try await starts(
            feeding: [AudioChunk(samples: second, startSample: 600 * 16_000)],
            segments: [[SegmentWord(text: "late", start: 0.5, end: 0.8)]]
        )
        XCTAssertEqual(result, [600.5])
    }

    func testMissingAudioKeepsLaterWordsOnTime() async throws {
        let second = [Float](repeating: 0.1, count: 16_000)
        let result = try await starts(
            feeding: [
                AudioChunk(samples: second, startSample: 0),
                AudioChunk(samples: second, startSample: 30 * 16_000),
            ],
            segments: [
                [SegmentWord(text: "before", start: 0.2, end: 0.4)],
                [SegmentWord(text: "after", start: 0.5, end: 0.8)],
            ]
        )
        XCTAssertEqual(result, [0.2, 30.5])
    }
}

// MARK: - Sample queue & frame rebasing

final class SampleQueueTests: XCTestCase {
    func testGapIsSilencePadded() {
        var queue = SampleQueue()
        queue.append(chunk: AudioChunk(samples: [1, 2], startSample: 0))
        queue.append(chunk: AudioChunk(samples: [3], startSample: 5))
        XCTAssertEqual(queue.samples, [1, 2, 0, 0, 0, 3])
        XCTAssertEqual(queue.startSample, 0)
    }

    func testLateStartAndLongGapAreReportedNotPadded() {
        var queue = SampleQueue()
        let block = [Float](repeating: 1, count: 1600)
        XCTAssertEqual(queue.append(chunk: AudioChunk(samples: block, startSample: 320_000)), 320_000)
        XCTAssertEqual(queue.append(chunk: AudioChunk(samples: block, startSample: 321_600)), 0)
        XCTAssertEqual(queue.append(chunk: AudioChunk(samples: block, startSample: 1_923_200)), 1_600_000)
        XCTAssertEqual(queue.append(chunk: AudioChunk(samples: block, startSample: 1_924_800)), 0)
        XCTAssertEqual(queue.count, 6400)
    }

    func testOverlapIsTrimmed() {
        var queue = SampleQueue()
        queue.append(chunk: AudioChunk(samples: [1, 2, 3], startSample: 0))
        queue.append(chunk: AudioChunk(samples: [9, 9], startSample: 2))
        XCTAssertEqual(queue.samples, [1, 2, 3, 9])
    }

    func testDropExcessRoundsToFramesAndAdvances() {
        var queue = SampleQueue()
        queue.append(chunk: AudioChunk(samples: [Float](repeating: 1, count: 1000), startSample: 1600))
        let dropped = queue.dropExcess(maximum: 500)
        XCTAssertEqual(dropped, 480) // 500 excess rounded down to 160-multiples
        XCTAssertEqual(queue.startSample, 2080)
        XCTAssertEqual(queue.count, 520)
    }
}

final class FrameRebaserTests: XCTestCase {
    func testAbsoluteFramesAfterDrop() {
        var rebaser = FrameRebaser()
        XCTAssertEqual(rebaser.absoluteFrame(fedIndex: 100), 100)
        rebaser.recordDrop(frames: 50, atFedIndex: 100)
        XCTAssertEqual(rebaser.absoluteFrame(fedIndex: 99), 99)
        XCTAssertEqual(rebaser.absoluteFrame(fedIndex: 100), 150)
        XCTAssertEqual(rebaser.absoluteFrame(fedIndex: 200), 250)
    }

    func testQueueDropBeforeASkipKeepsBothInPlace() {
        var rebaser = FrameRebaser()
        // Frames 0..<100 wait, then session time jumps by 1000 frames.
        rebaser.recordDrop(frames: 1000, atFedIndex: 100)
        // The oldest 40 waiting frames are thrown away.
        rebaser.recordQueueDrop(frames: 40, atFedIndex: 0)
        XCTAssertEqual(rebaser.absoluteFrame(fedIndex: 0), 40)
        XCTAssertEqual(rebaser.absoluteFrame(fedIndex: 59), 99)
        XCTAssertEqual(rebaser.absoluteFrame(fedIndex: 60), 1100)
    }

    func testSegmentsSplitAtBreakpoint() {
        var rebaser = FrameRebaser()
        rebaser.recordDrop(frames: 10, atFedIndex: 100)
        let pieces = rebaser.segments(fedStart: 90, frameCount: 30)
        XCTAssertEqual(pieces.count, 2)
        XCTAssertEqual(pieces[0].fedOffset, 0)
        XCTAssertEqual(pieces[0].frameCount, 10)
        XCTAssertEqual(pieces[0].absoluteFirstFrame, 90)
        XCTAssertEqual(pieces[1].fedOffset, 10)
        XCTAssertEqual(pieces[1].frameCount, 20)
        XCTAssertEqual(pieces[1].absoluteFirstFrame, 110)
    }
}

// MARK: - Apple accumulator

final class AppleAccumulatorTests: XCTestCase {
    func testVolatileAndFinalFlowWithoutDuplicates() {
        var acc = AppleResultAccumulator()
        var partial = acc.volatile(text: "hello wor", start: 0, end: 0.5)
        XCTAssertEqual(partial, "hello wor")
        partial = acc.volatile(text: "hello world", start: 0, end: 0.6)
        XCTAssertEqual(partial, "hello world")

        let words = [
            TranscriptWord(text: "hello", start: 0.0, end: 0.3),
            TranscriptWord(text: "world", start: 0.3, end: 0.6),
        ]
        let outcome = acc.final(words: words, finalizationTime: 0.6)
        XCTAssertEqual(outcome.newWords.map(\.text), ["hello", "world"])
        XCTAssertEqual(outcome.partialText, "")

        // Same final delivered again must never emit twice.
        let again = acc.final(words: words, finalizationTime: 0.6)
        XCTAssertTrue(again.newWords.isEmpty)
    }

    func testRunSplittingDistributesTime() {
        let words = TimedRunSplitter.words(fromRuns: [(text: "hello world again", start: 0, end: 0.9)])
        XCTAssertEqual(words.map(\.text), ["hello", "world", "again"])
        XCTAssertEqual(words.first?.start ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(words.last?.end ?? -1, 0.9, accuracy: 0.0001)
        XCTAssertTrue(words[0].end <= words[1].start + 0.0001)
        XCTAssertTrue(words[1].end <= words[2].start + 0.0001)
    }
}

// MARK: - Error mapping

final class SpeechErrorMappingTests: XCTestCase {
    func testAsrErrors() {
        XCTAssertEqual(SpeechErrorMapping.map(ASRError.notInitialized), .engineUnavailable)
        XCTAssertEqual(SpeechErrorMapping.map(ASRError.modelLoadFailed), .modelMissing)
        XCTAssertEqual(SpeechErrorMapping.map(ASRError.processingFailed("boom")), .modelFailed("boom"))
    }

    func testSpeechErrorPassesThrough() {
        XCTAssertEqual(SpeechErrorMapping.map(SpeechError.microphoneDenied), .microphoneDenied)
    }

    func testPrepareFailuresBecomeModelFailed() {
        XCTAssertEqual(SpeechErrorMapping.asPrepareFailure(SpeechError.modelMissing), .modelMissing)
        if case .modelFailed = SpeechErrorMapping.asPrepareFailure(ASRError.modelLoadFailed) {} else {
            XCTFail("a model that does not load is not a missing download")
        }
        XCTAssertEqual(
            SpeechErrorMapping.asPrepareFailure(SpeechError.engineUnavailable),
            .modelFailed("Speech engine unavailable on this device"))
        if case .modelFailed = SpeechErrorMapping.asPrepareFailure(NSError(domain: "x", code: 1)) {
            // ok
        } else {
            XCTFail("expected modelFailed")
        }
    }
}

// MARK: - Voice embedder guards

final class VoiceEmbedderGuardTests: XCTestCase {
    func testTooShortRejectedBeforePrepare() async {
        let embedder = VoiceEmbedder()
        do {
            _ = try await embedder.embedding(for: [Float](repeating: 0, count: 16_000))
            XCTFail("expected tooShort")
        } catch let error as VoiceEmbedderError {
            XCTAssertEqual(error, .tooShort(seconds: 1.0))
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    func testPrepareWithMissingModelThrowsModelMissing() async {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let embedder = VoiceEmbedder(modelsBaseDirectory: temp)
        do {
            try await embedder.prepare()
            XCTFail("expected modelMissing")
        } catch let error as SpeechError {
            XCTAssertEqual(error, .modelMissing)
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }
}

// MARK: - Factory

final class SpeechFactoryTests: XCTestCase {
    func testMakeEngineIDs() {
        XCTAssertEqual(SpeechFactory.makeEngine(.nemotron).id, .nemotron)
        XCTAssertEqual(SpeechFactory.makeEngine(.apple).id, .apple)
    }

    func testRecommendedDefaultIsAlwaysNemotron() {
        XCTAssertEqual(SpeechFactory.recommendedDefaultID(), .nemotron)
    }

    func testAllInstallersCoverSpeechModels() {
        let models = SpeechFactory.allInstallers().map(\.model)
        XCTAssertEqual(models, [.nemotronSpeech, .appleSpeech, .speakerFocus, .voiceMatch])
    }

    func testModuleNamespaceExists() {
        XCTAssertNotNil(IconiqSpeech.self)
    }
}
