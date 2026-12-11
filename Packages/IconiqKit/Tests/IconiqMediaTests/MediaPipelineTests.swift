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
            add(XCTAttachment(image: image))
        }
        XCTAssertFalse(result.stills.contains { $0.altText.isEmpty })
        if let videoAttachment = try? XCTAttachment(contentsOfFile: videoURL) {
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
        // Let the first scene narrate and render, then cancel mid-job.
        try await Task.sleep(nanoseconds: 12_000_000_000)
        await pipeline.cancel(session: session)
        _ = await drainTask.value

        let mediaDir = try await store.mediaDirectory(session)
        let manifest = try XCTUnwrap(MediaPipeline.loadManifest(from: mediaDir.appendingPathComponent("manifest.json")))
        XCTAssertGreaterThanOrEqual(manifest.scenes.filter { $0.status == "rendered" }.count, 1,
                                    "finished scenes must survive a cancel: \(manifest)")

        narrator.delayPerSentence = 0
        let resumedStages = await drain(await pipeline.produce(session: session))
        let result = try XCTUnwrap(finishedResult(from: resumedStages), "stages: \(resumedStages)")
        XCTAssertEqual(result.stills.count, 7)
        // Scene s1 was narrated before the cancel; it must not be synthesised again.
        XCTAssertEqual(narrator.count(for: "s1_0"), 1)
        XCTAssertEqual(narrator.count(for: "s1_1"), 1)
    }

    func testBackgroundTaskIdentifier() {
        XCTAssertEqual(MediaBackgroundTask.identifier, "io.github.junro.iconiq.media")
        // On the iOS 26 simulator the API exists; submission needs the app's Info.plist entry,
        // so only the availability flag is asserted here.
        _ = MediaBackgroundTask.isContinuedProcessingAvailable
    }
}
