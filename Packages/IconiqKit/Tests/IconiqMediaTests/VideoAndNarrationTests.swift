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
        XCTAssertTrue(SpeechText.speakable("6 → glucose").contains("arrow"))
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
        try writer.appendAudio(fileURL: audios[0].fileURL, at: .zero)
        for frame in 0..<30 {
            try writer.appendFrame(image: image, presentationTime: CMTime(seconds: Double(frame) / 30, preferredTimescale: 600))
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
}
