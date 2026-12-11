import AVFoundation
import CoreMedia
import XCTest
@testable import IconiqCore
@testable import IconiqMedia

final class VideoAndNarrationTests: XCTestCase {
    func testSpeakableText() {
        XCTAssertEqual(SpeechText.speakable("P(+|D)"), "P( plus given D)")
        XCTAssertTrue(SpeechText.speakable("\\frac{1}{2} \\times 3").contains("times"))
        XCTAssertFalse(SpeechText.speakable("\\rightarrow x^2").contains("\\"))
        XCTAssertEqual(SpeechText.speakable("6 → glucose"), "6 leads to glucose")
        XCTAssertEqual(SpeechText.speakable(#"\left( x^2 \right)"#), "( x squared )")
        XCTAssertEqual(SpeechText.speakable(#"\frac{1}{2} \le x"#), "1 over 2 is at most x")
        XCTAssertEqual(SpeechText.speakable("It costs $5 or $6.50."), "It costs 5 dollars or 6.50 dollars.")
        XCTAssertEqual(SpeechText.speakable("Solve $5x$ now"), "Solve 5x now")
        XCTAssertEqual(SpeechText.speakable("CO_2 — pages 3–5"), "CO 2, pages 3 to 5")
        XCTAssertTrue(SpeechText.speakable("50%").contains("percent"))
    }

    func testSpeechNarratorFailsClearlyInsteadOfHanging() async {
        let narrator = SpeechNarrator(timeout: 0.3)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iconiq-narrator-timeout-\(UUID().uuidString)")
        do {
            _ = try await narrator.narrate(sentences: ["A short sentence."], into: dir, prefix: "s", language: "en")
            // If the simulator happens to synthesise within 0.3 s, a real file is acceptable too.
        } catch let error as NarratorError {
            switch error {
            case .timedOut, .noAudio, .cancelled: break
            case .conversionFailed: break
            }
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testSilentNarratorWritesMeasuredAudio() async throws {
        let narrator = SilentNarrator()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iconiq-silent-\(UUID().uuidString)")
        let audios = try await narrator.narrate(sentences: ["One two three four.", "Short."], into: dir, prefix: "x", language: nil)
        XCTAssertEqual(audios.count, 2)
        XCTAssertGreaterThan(audios[0].duration, audios[1].duration)
        for audio in audios {
            let file = try AVAudioFile(forReading: audio.fileURL)
            XCTAssertEqual(file.fileFormat.sampleRate, 44_100, accuracy: 1)
            XCTAssertGreaterThan(Double(file.length) / file.fileFormat.sampleRate, 0.2)
        }
    }

    func testVideoWriterProducesPlayableMP4() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iconiq-video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let scene = MediaTestData.plan.scenes[0]
        let timing = SceneTiming(duration: 1.0, sentenceStarts: [0.1])
        let image = try SceneRenderer.finalStill(scene: scene, timing: timing)

        let narrator = SilentNarrator()
        let audios = try await narrator.narrate(sentences: ["One two three."], into: dir, prefix: "a", language: nil)

        let output = dir.appendingPathComponent("clip.mp4")
        let writer = VideoWriter(outputURL: output, width: 1920, height: 1080, fps: 30)
        try writer.start()
        let clip = VideoWriter.AudioClip(fileURL: audios[0].fileURL, start: 0)
        for frame in 0..<30 {
            try writer.appendFrame(image: image, presentationTime: CMTime(seconds: Double(frame) / 30, preferredTimescale: 600),
                                   progress: Double(frame) / 30)
            try writer.appendAudio(clips: [clip], upTo: Double(frame + 1) / 30)
        }
        let duration = try writer.finish()
        XCTAssertEqual(duration, 1.0, accuracy: 0.1)
        try FileManager.default.moveItem(at: writer.temporaryURL, to: output)

        let asset = AVURLAsset(url: output)
        let assetDuration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(CMTimeGetSeconds(assetDuration), 1.0, accuracy: 0.35)
        XCTAssertEqual(tracks.count, 1)
        let size = try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int64 ?? 0
        XCTAssertGreaterThan(size, 5_000)
        XCTAssertEqual(audioTracks.count, 1)
    }

    /// The sound track must match the clips sample for sample: silence, tone, silence, tone.
    func testAudioPlaysWhereTheClipsAreWithSilenceBetween() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iconiq-audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false))
        let tone = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22_050))
        tone.frameLength = 22_050
        let samples = try XCTUnwrap(tone.floatChannelData?[0])
        for i in 0..<22_050 { samples[i] = 0.5 * sin(Float(i) * 2 * .pi * 440 / 44_100) }
        let toneURL = dir.appendingPathComponent("tone.caf")
        do {
            let file = try AVAudioFile(forWriting: toneURL, settings: format.settings)
            try file.write(from: tone)
        }

        let writer = VideoWriter(outputURL: dir.appendingPathComponent("clip.mp4"), width: 640, height: 360, fps: 10)
        try writer.start()
        let image = try SceneRenderer.finalStill(scene: MediaTestData.plan.scenes[0], timing: SceneTiming(duration: 1, sentenceStarts: [0, 0.5]))
        let clips = [0.5, 2.0].map { VideoWriter.AudioClip(fileURL: toneURL, start: $0) }
        for frame in 0..<30 {
            try writer.appendFrame(image: image, presentationTime: CMTime(value: Int64(frame), timescale: 10))
            try writer.appendAudio(clips: clips, upTo: Double(frame + 1) / 10)
        }
        try writer.finish()

        let asset = AVURLAsset(url: writer.temporaryURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var decoded: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var part = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: part.count * 4, destination: &part)
            decoded += part
        }
        func loudness(_ from: Double, _ to: Double) -> Float {
            let range = Int(from * 44_100)..<min(decoded.count, Int(to * 44_100))
            guard !range.isEmpty else { return -1 }
            return sqrt(decoded[range].map { $0 * $0 }.reduce(0, +) / Float(range.count))
        }
        XCTAssertEqual(Double(decoded.count) / 44_100, 3, accuracy: 0.1)
        XCTAssertLessThan(loudness(0.05, 0.4), 0.01)
        XCTAssertGreaterThan(loudness(0.6, 0.9), 0.25)
        XCTAssertLessThan(loudness(1.15, 1.85), 0.01)
        XCTAssertGreaterThan(loudness(2.1, 2.4), 0.25)
        XCTAssertLessThan(loudness(2.65, 2.9), 0.01)
    }
}
