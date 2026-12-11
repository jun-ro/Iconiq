import Foundation
import XCTest
@testable import IconiqCore

/// A simulated 3-hour lecture: about 27,000 words and 1.08M speaker frames.
/// Checks the pipeline stays fast and the attributor/builder state stays
/// bounded (frame buffer capped, pending cleared, builder holding only the
/// current partial segment).
final class ThreeHourSimulationTests: XCTestCase {
    func testThreeHourLecture() {
        let started = Date.now
        var builder = SegmentBuilder(startID: 0)
        var attributor = SpeakerAttributor() // defaults: 6000-frame buffer, 60 s pending timeout
        var segments: [TranscriptSegment] = []
        var wordCount = 0

        // 3 hours in 10-second blocks: 1000 frames and 25 words per block.
        for block in 0..<1080 {
            let blockStart = Double(block) * 10
            var probabilities: [Float] = []
            probabilities.reserveCapacity(2000)
            for _ in 0..<1000 { probabilities.append(0.9); probabilities.append(0.1) }
            let changed = attributor.addFrames(SpeakerFrames(firstFrame: block * 1000, slotCount: 2, probabilities: probabilities))
            segments.append(contentsOf: changed)

            for w in 0..<25 {
                let index = block * 25 + w
                let start = blockStart + Double(w) * 0.4
                let isSentenceEnd = (index + 1) % 10 == 0
                let word = TranscriptWord(text: isSentenceEnd ? "word\(index)." : "word\(index)", start: start, end: start + 0.3)
                wordCount += 1
                let produced = builder.append(word)
                if !produced.isEmpty {
                    segments.append(contentsOf: attributor.label(produced))
                }
            }
            // Words older than 5 s reach disk even mid-sentence.
            let aged = builder.flushOlderThan(blockStart + 10)
            if !aged.isEmpty {
                segments.append(contentsOf: attributor.label(aged))
            }
        }
        let flushed = builder.flush()
        if !flushed.isEmpty {
            segments.append(contentsOf: attributor.label(flushed))
        }
        segments.append(contentsOf: attributor.finalize())

        let elapsed = Date.now.timeIntervalSince(started)

        XCTAssertEqual(wordCount, 27_000)
        XCTAssertEqual(segments.reduce(0) { $0 + $1.words.count }, 27_000)
        XCTAssertEqual(segments.map(\.id), Array(0..<segments.count))
        XCTAssertTrue(segments.allSatisfy { $0.words.count <= 40 })
        XCTAssertTrue(segments.allSatisfy { $0.words.allSatisfy { $0.speaker == .slot(0) } })

        // Bounded state after 3 hours.
        XCTAssertLessThanOrEqual(attributor.bufferedFrameCount, 6_000)
        XCTAssertEqual(attributor.pendingSegmentCount, 0)
        XCTAssertLessThanOrEqual(builder.pendingWordCount, 40)
        XCTAssertEqual(attributor.heardSeconds(forSlot: 0), 10_800, accuracy: 1.0)
        XCTAssertEqual(attributor.heardSeconds(forSlot: 1), 0, accuracy: 0.001)

        // Generous ceiling: this is a debug-build CI runner, and the point
        // is "seconds, not minutes" (no quadratic blow-up).
        XCTAssertLessThan(elapsed, 30, "3-hour simulation took \(elapsed)s")
    }
}
