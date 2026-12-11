import AudioToolbox
import AVFoundation
import Foundation
import XCTest
@testable import IconiqSpeech
import IconiqCore

final class LoadRaceTests: XCTestCase {
    actor LateBox {
        private(set) var values: [String] = []
        func append(_ value: String) { values.append(value) }
    }

    func testWithinTimeoutReturnsValue() async throws {
        let late = LateBox()
        let value = try await LoadRace.run(timeout: 5, operation: { "ok" }, onLateResult: { v in Task { await late.append(v) } })
        XCTAssertEqual(value, "ok")
        try await Task.sleep(nanoseconds: 100_000_000)
        let lateValues = await late.values
        XCTAssertTrue(lateValues.isEmpty)
    }

    func testLateResultIsDiscardedToCleanupHook() async {
        let late = LateBox()
        do {
            _ = try await LoadRace.run(timeout: 0.05, operation: {
                try await Task.sleep(nanoseconds: 400_000_000)
                return "late"
            }, onLateResult: { v in
                Task { await late.append(v) }
            })
            XCTFail("expected timeout")
        } catch NemotronLoadError.timedOut {
            // expected
        } catch {
            XCTFail("wrong error: \(error)")
        }
        // The late operation still finishes and must be handed to the
        // cleanup hook, never surfaced as the result.
        for _ in 0..<50 {
            if await !late.values.isEmpty { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let lateValues = await late.values
        XCTAssertEqual(lateValues, ["late"])
    }
}

final class ComputeDiagnosticsTests: XCTestCase {
    func testStoredUnitsRoundTrip() {
        let suite = "iconiq-diag-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(NemotronComputeDiagnostics.storedComputeUnits(defaults: defaults))
        NemotronComputeDiagnostics.store(.cpuOnly, defaults: defaults)
        XCTAssertEqual(NemotronComputeDiagnostics.storedComputeUnits(defaults: defaults), .cpuOnly)
    }
}

final class SafetyAudioWriterTests: XCTestCase {
    func testSegmentIndexPlanner() {
        XCTAssertEqual(SafetyAudioWriter.segmentIndex(forStartSample: 0), 0)
        XCTAssertEqual(SafetyAudioWriter.segmentIndex(forStartSample: 479_999), 0)
        XCTAssertEqual(SafetyAudioWriter.segmentIndex(forStartSample: 480_000), 1)
        XCTAssertEqual(SafetyAudioWriter.segmentIndex(forStartSample: 960_001), 2)
    }

    func testSegmentNamingSortsChronologically() {
        XCTAssertEqual(SafetyAudioWriter.segmentName(index: 7), "segment-000007.m4a")
        let names = (0..<12).map { SafetyAudioWriter.segmentName(index: $0) }
        XCTAssertEqual(names, names.sorted())
    }

    func testRollingSegmentsAreWrittenAndReadable() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = SafetyAudioWriter(url: directory)
        // Two segments' worth plus a bit, in small chunks.
        var written: Int64 = 0
        while written < Int64(SafetyAudioWriter.segmentSamples) + 1600 {
            writer.write(samples: [Float](repeating: 0.1, count: 1600), startSample: written)
            written += 1600
        }
        writer.close()
        let segments = SafetyAudioWriter.segmentURLs(in: directory)
        XCTAssertEqual(segments.count, 2)
        // First (closed) segment must be a readable AAC file with ~30 s.
        let first = try AVAudioFile(forReading: segments[0])
        XCTAssertEqual(Double(first.length) / first.processingFormat.sampleRate, 30, accuracy: 1.0)
    }

    func testCAFSafetyFileIsWritten() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = SafetyAudioWriter(url: url)
        writer.write(samples: [Float](repeating: 0.25, count: 16000), startSample: 0)
        writer.close()
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 1, accuracy: 0.2)
    }
}

extension SafetyAudioWriterTests {
    func testCAFIsReadableWithoutClosing() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = SafetyAudioWriter(url: url)
        for _ in 0..<20 { writer.write(samples: [Float](repeating: 0.25, count: 1600), startSample: 0) }
        // No close: the app was killed here.
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.length, 32_000)
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32_000))
        try file.read(into: buffer)
        XCTAssertEqual(try XCTUnwrap(buffer.floatChannelData)[0][31_999], 0.25, accuracy: 0.001)

        writer.write(samples: [Float](repeating: 0.25, count: 1600), startSample: 0)
        writer.close()
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 33_600)
    }
}

// MARK: - FileTranscriber with a scripted engine

actor ScriptedEngine: SpeechEngine {
    let id: SpeechEngineID = .nemotron
    private var continuation: AsyncThrowingStream<SpeechEvent, Error>.Continuation?
    private(set) var fedChunks = 0
    private(set) var fedSamples = 0
    private(set) var prepared = false

    func prepare() async throws { prepared = true }

    func start(locale: Locale) async throws -> AsyncThrowingStream<SpeechEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<SpeechEvent, Error>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        return stream
    }

    func feed(_ chunk: AudioChunk) async throws {
        fedChunks += 1
        fedSamples += chunk.samples.count
    }

    func finish() async throws {
        _ = continuation?.yield(.words([TranscriptWord(text: "recovered", start: 0.1, end: 0.3)]))
        continuation?.finish()
        continuation = nil
    }
}

final class FileTranscriberTests: XCTestCase {
    private func makeAudioFile(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("caf")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
        ]
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let frames = AVAudioFrameCount(seconds * 16_000)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            try file.write(from: buffer)
        }
        return url
    }

    func testTranscribesFromStartTimeWithAbsoluteTimes() async throws {
        let url = try makeAudioFile(seconds: 2)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = ScriptedEngine()
        let transcriber = FileTranscriber(engine: engine)
        let progressLock = NSLock()
        var progressValues: [Double] = []
        let words = try await transcriber.transcribe(fileURL: url, startTime: 1.0, locale: Locale(identifier: "en_US")) { value in
            progressLock.lock(); progressValues.append(value); progressLock.unlock()
        }
        XCTAssertEqual(words.map(\.text), ["recovered"])
        XCTAssertEqual(words.first?.start ?? -1, 1.1, accuracy: 0.0001)
        XCTAssertEqual(words.first?.end ?? -1, 1.3, accuracy: 0.0001)
        XCTAssertEqual(progressValues.last ?? -1, 1.0, accuracy: 0.0001)
        let fed = await engine.fedChunks
        XCTAssertGreaterThan(fed, 0)
    }

    func testStopsAtEndTime() async throws {
        let url = try makeAudioFile(seconds: 20)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = ScriptedEngine()
        _ = try await FileTranscriber(engine: engine).transcribe(fileURL: url, startTime: 5, endTime: 8)
        let fed = await engine.fedSamples
        XCTAssertEqual(Double(fed) / 16_000, 3, accuracy: 0.05)
    }

    func testMissingFileThrows() async {
        let transcriber = FileTranscriber(engine: ScriptedEngine())
        do {
            _ = try await transcriber.transcribe(fileURL: URL(fileURLWithPath: "/nonexistent/audio.caf"))
            XCTFail("expected error")
        } catch {
            XCTAssertTrue(error is SpeechError)
            XCTAssertNotEqual(error as? SpeechError, .modelMissing)
        }
    }
}
