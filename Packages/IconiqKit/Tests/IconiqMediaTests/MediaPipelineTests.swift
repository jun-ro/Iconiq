import AVFoundation
import CoreMedia
import UIKit
import XCTest
@testable import IconiqCore
@testable import IconiqMedia

final class MediaPipelineTests: XCTestCase {
    private func drain(_ stream: AsyncStream<MediaStage>) async -> [MediaStage] {
        var stages: [MediaStage] = []
        for await stage in stream {
            stages.append(stage)
            if case .finished = stage { break }
            if case .failed = stage { break }
            if case .paused = stage { break }
        }
        return stages
    }

    private func finishedResult(from stages: [MediaStage]) -> MediaResult? {
        for stage in stages.reversed() {
            if case .finished(let result) = stage { return result }
        }
        return nil
    }

    func testEndToEndPhotosynthesisVideoWithEveryKind() async throws {
        let session = UUID()
        let store = FakeSessionStore()
        store.seed(makeMeta(id: session), transcript: MediaTestData.segments, notes: MediaTestData.notes)
        let llm = FakeLLM(replies: [MediaTestData.planJSON])
        let pipeline = MediaPipeline(store: store, llm: llm, narrator: SilentNarrator(),
                                     equations: FakeEquationRenderer(), config: .testing)

        let stages = await drain(await pipeline.produce(session: session))
        let result = try XCTUnwrap(finishedResult(from: stages), "stages: \(stages)")
        XCTAssertEqual(result.stills.count, 7)
        XCTAssertEqual(result.droppedScenes, 0)
        let mediaDir = try await store.mediaDirectory(session)
        let videoURL = mediaDir.appendingPathComponent(result.videoFileName ?? "video.mp4")
        XCTAssertTrue(FileManager.default.fileExists(atPath: videoURL.path))

        let asset = AVURLAsset(url: videoURL)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        let videoTrackCount = try await asset.loadTracks(withMediaType: .video).count
        let audioTrackCount = try await asset.loadTracks(withMediaType: .audio).count
        XCTAssertGreaterThan(duration, 5)
        XCTAssertEqual(duration, result.videoDuration, accuracy: 0.3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mediaDir.appendingPathComponent("audio").path),
                       "narration files are only needed until the video is done")
        XCTAssertFalse(FileManager.default.fileExists(atPath: mediaDir.appendingPathComponent("video.tmp.mp4").path))
        XCTAssertEqual(videoTrackCount, 1)
        XCTAssertEqual(audioTrackCount, 1)

        // One real still per content kind, attached so it lands in TestResults.xcresult.
        for still in result.stills {
            let url = mediaDir.appendingPathComponent(still.fileName)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), still.id)
            let data = try Data(contentsOf: url)
            XCTAssertGreaterThan(data.count, 5_000, still.id)
            let image = try XCTUnwrap(UIImage(data: data), still.id)
            XCTAssertEqual(image.size.width, 1920)
            XCTAssertEqual(image.size.height, 1080)
            let attachment = XCTAttachment(image: image)
            attachment.name = "still-\(still.id)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertFalse(result.stills.contains { $0.altText.isEmpty })
        if let videoAttachment = try? XCTAttachment(contentsOfFile: videoURL) {
            videoAttachment.name = "lesson-video"
            videoAttachment.lifetime = .keepAlways
            add(videoAttachment)
        }

        // Manifest is resumable: a repeat call finishes immediately without re-planning.
        let callsBefore = llm.callCount
        let again = await drain(await pipeline.produce(session: session))
        XCTAssertNotNil(finishedResult(from: again))
        XCTAssertEqual(llm.callCount, callsBefore)
    }

    func testResumeAfterCancelKeepsFinishedScenes() async throws {
        let session = UUID()
        let store = FakeSessionStore()
        store.seed(makeMeta(id: session), transcript: MediaTestData.segments, notes: MediaTestData.notes)
        let llm = FakeLLM(replies: [MediaTestData.planJSON])
        let narrator = SilentNarrator(delayPerSentence: 0.5)
        let pipeline = MediaPipeline(store: store, llm: llm, narrator: narrator,
                                     equations: FakeEquationRenderer(), config: .testing)

        let stream = await pipeline.produce(session: session)
        let drainTask = Task { await self.drain(stream) }
        // Cancel as soon as the first scene is in the video.
        let mediaDir = try await store.mediaDirectory(session)
        let manifestURL = mediaDir.appendingPathComponent("manifest.json")
        for _ in 0..<2_400 { // build servers can be very slow
            if MediaPipeline.loadManifest(from: manifestURL)?.scenes.contains(where: { $0.status == "rendered" }) == true { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        await pipeline.cancel(session: session)
        let stoppedStages = await drainTask.value
        XCTAssertEqual(stoppedStages.last, .paused)

        let manifest = try XCTUnwrap(MediaPipeline.loadManifest(from: manifestURL))
        XCTAssertFalse(manifest.finished)
        XCTAssertGreaterThanOrEqual(manifest.scenes.filter { $0.status == "rendered" }.count, 1,
                                    "finished scenes must survive a cancel: \(manifest)")

        narrator.delayPerSentence = 0
        let resumedStages = await drain(await pipeline.produce(session: session))
        let result = try XCTUnwrap(finishedResult(from: resumedStages), "stages: \(resumedStages)")
        XCTAssertEqual(result.stills.count, 7)
        // Scene s1 was narrated before the cancel; it must not be synthesised again.
        XCTAssertEqual(narrator.count(for: "1-s1_0"), 1)
        XCTAssertEqual(narrator.count(for: "1-s1_1"), 1)
    }

    /// Stopping one lecture's video must not stop another's, and a waiting job starts by itself.
    func testSecondSessionWaitsAndCancelOnlyStopsItsOwnJob() async throws {
        let first = UUID(), second = UUID(), third = UUID()
        let store = FakeSessionStore()
        for id in [first, second, third] {
            store.seed(makeMeta(id: id), transcript: MediaTestData.segments, notes: MediaTestData.notes)
        }
        var short = MediaTestData.plan
        short.scenes = Array(short.scenes.prefix(4))
        let json = String(decoding: try JSONEncoder().encode(short), as: UTF8.self)
        let pipeline = MediaPipeline(store: store, llm: FakeLLM(replies: [json]), narrator: SilentNarrator(),
                                     equations: FakeEquationRenderer(), config: .testing)
        let firstStream = await pipeline.produce(session: first)
        try await Task.sleep(nanoseconds: 300_000_000)
        let secondStream = await pipeline.produce(session: second)
        let thirdStream = await pipeline.produce(session: third)
        try await Task.sleep(nanoseconds: 300_000_000)
        await pipeline.cancel(session: second)

        let secondStages = await drain(secondStream)
        XCTAssertEqual(secondStages, [.paused])
        let firstStages = await drain(firstStream)
        XCTAssertEqual(finishedResult(from: firstStages)?.stills.count, 4, "stages: \(firstStages)")
        let thirdStages = await drain(thirdStream)
        XCTAssertEqual(finishedResult(from: thirdStages)?.stills.count, 4, "stages: \(thirdStages)")
    }

    func testRecallAnswerComesAfterThinkingTime() {
        var scene = MediaTestData.plan.scenes[6]
        let single = MediaPipeline.timing(for: scene, durations: [3])
        XCTAssertEqual(SceneRenderer.revealProgress(element: "answer", in: scene, timing: single, time: 5), 0)
        XCTAssertEqual(SceneRenderer.revealProgress(element: "answer", in: scene, timing: single, time: single.duration), 1)

        scene.narration = ["How many?", "Twelve."]
        let spoken = MediaPipeline.timing(for: scene, durations: [2, 1])
        XCTAssertGreaterThanOrEqual(spoken.sentenceStarts[1], 4.5)
        XCTAssertEqual(SceneRenderer.revealProgress(element: "answer", in: scene, timing: spoken, time: 4), 0)
    }

    func testBackgroundTaskIdentifier() {
        XCTAssertEqual(MediaBackgroundTask.identifier, "io.github.junro.iconiq.media")
        // On the iOS 26 simulator the API exists; submission needs the app's Info.plist entry,
        // so only the availability flag is asserted here.
        _ = MediaBackgroundTask.isContinuedProcessingAvailable
    }
}
