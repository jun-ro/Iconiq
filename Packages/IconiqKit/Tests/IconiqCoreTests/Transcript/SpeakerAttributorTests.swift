import Foundation
import XCTest
@testable import IconiqCore

final class SpeakerAttributorTests: XCTestCase {
    /// `seconds` of frames starting at `firstFrame`, slotCount 2 by default.
    private func frames(firstFrame: Int = 0, seconds: TimeInterval = 1, slot0: Float, slot1: Float) -> SpeakerFrames {
        let count = Int(seconds / SpeakerFrames.frameDuration)
        var probabilities: [Float] = []
        probabilities.reserveCapacity(count * 2)
        for _ in 0..<count { probabilities.append(slot0); probabilities.append(slot1) }
        return SpeakerFrames(firstFrame: firstFrame, slotCount: 2, probabilities: probabilities)
    }

    private func segment(_ id: Int = 0, _ text: String, _ start: TimeInterval, _ end: TimeInterval) -> TranscriptSegment {
        TranscriptSegment(id: id, words: [TranscriptWord(text: text, start: start, end: end)])
    }

    func testHighestSlotAtOrAboveThresholdWins() {
        var attributor = SpeakerAttributor()
        _ = attributor.addFrames(frames(slot0: 0.9, slot1: 0.1))
        let labelled = attributor.label([segment(0, "hi", 0, 1)])
        XCTAssertEqual(labelled.first?.words.first?.speaker, .slot(0))
        XCTAssertEqual(attributor.pendingSegmentCount, 0)
    }

    func testThresholdExactWins() {
        var attributor = SpeakerAttributor()
        _ = attributor.addFrames(frames(slot0: 0.5, slot1: 0.49))
        let labelled = attributor.label([segment(0, "hi", 0, 1)])
        XCTAssertEqual(labelled.first?.words.first?.speaker, .slot(0))
    }

    func testTwoSlotsAboveThresholdIsOverlap() {
        var attributor = SpeakerAttributor()
        _ = attributor.addFrames(frames(slot0: 0.8, slot1: 0.7))
        let labelled = attributor.label([segment(0, "hi", 0, 1)])
        XCTAssertEqual(labelled.first?.words.first?.speaker, .overlap)
    }

    func testNoSlotAboveThresholdIsUnknown() {
        var attributor = SpeakerAttributor()
        _ = attributor.addFrames(frames(slot0: 0.4, slot1: 0.3))
        let labelled = attributor.label([segment(0, "hi", 0, 1)])
        XCTAssertEqual(labelled.first?.words.first?.speaker, .unknown)
    }

    func testAveragingAcrossWordFrames() {
        var attributor = SpeakerAttributor()
        // First half slot0, second half slot1: slot0 in first, slot1 over
        // 0.5...1.0, and a 0...1 word averages to a tie at 0.55/0.45.
        _ = attributor.addFrames(frames(firstFrame: 0, seconds: 0.5, slot0: 1.0, slot1: 0.0))
        _ = attributor.addFrames(frames(firstFrame: 50, seconds: 0.5, slot0: 0.1, slot1: 0.9))
        let labelled = attributor.label([
            segment(0, "a", 0, 0.5), segment(1, "b", 0.5, 1.0), segment(2, "c", 0, 1.0),
        ])
        XCTAssertEqual(labelled[0].words.first?.speaker, .slot(0))
        XCTAssertEqual(labelled[1].words.first?.speaker, .slot(1))
        XCTAssertEqual(labelled[2].words.first?.speaker, .slot(0)) // 0.55 vs 0.45
    }

    func testFramesNotArrivedStayPendingThenRelabelOnArrival() {
        var attributor = SpeakerAttributor()
        let labelled = attributor.label([segment(3, "hi", 0, 1)])
        XCTAssertEqual(labelled.first?.words.first?.speaker, .pending)
        XCTAssertEqual(attributor.pendingSegmentCount, 1)

        let changed = attributor.addFrames(frames(slot0: 0.2, slot1: 0.9))
        XCTAssertEqual(changed.map(\.id), [3])
        XCTAssertEqual(changed.first?.words.first?.speaker, .slot(1))
        XCTAssertEqual(attributor.pendingSegmentCount, 0)

        // No further change is reported for the already-resolved segment.
        XCTAssertEqual(attributor.addFrames(frames(firstFrame: 200, slot0: 0.9, slot1: 0.1)), [])
    }

    func testOutOfOrderFramesJoinByAbsoluteTime() {
        var attributor = SpeakerAttributor()
        _ = attributor.label([segment(0, "late", 2, 3), segment(1, "early", 0, 1)])
        let lateChanged = attributor.addFrames(frames(firstFrame: 200, slot0: 0.9, slot1: 0.1))
        let changed = attributor.addFrames(frames(firstFrame: 0, slot0: 0.1, slot1: 0.9))
        XCTAssertEqual(Set(lateChanged.map(\.id)), [0])
        XCTAssertEqual(Set(changed.map(\.id)), [1])
        XCTAssertEqual(lateChanged.first { $0.id == 0 }?.words.first?.speaker, .slot(0))
        XCTAssertEqual(changed.first { $0.id == 1 }?.words.first?.speaker, .slot(1))
    }

    func testGapMakesWordPendingUntilFinalize() {
        var attributor = SpeakerAttributor()
        _ = attributor.addFrames(frames(firstFrame: 0, seconds: 0.5, slot0: 0.9, slot1: 0.1))
        _ = attributor.addFrames(frames(firstFrame: 150, seconds: 0.5, slot0: 0.9, slot1: 0.1))
        // Word spans 0...2 with a 0.5...1.5 hole: stays pending.
        let labelled = attributor.label([segment(0, "hi", 0, 2)])
        XCTAssertEqual(labelled.first?.words.first?.speaker, .pending)
        // Finalize decides from the frames that exist.
        let finalized = attributor.finalize()
        XCTAssertEqual(finalized.first?.words.first?.speaker, .slot(0))
        XCTAssertEqual(attributor.pendingSegmentCount, 0)
    }

    func testFinalizeTurnsFramelessWordsUnknown() {
        var attributor = SpeakerAttributor()
        _ = attributor.label([segment(5, "hi", 0, 1)])
        let finalized = attributor.finalize()
        XCTAssertEqual(finalized.map(\.id), [5])
        XCTAssertEqual(finalized.first?.words.first?.speaker, .unknown)
    }

    func testFinalizeSegmentsVariant() {
        var attributor = SpeakerAttributor()
        let decided = attributor.finalize(segments: [segment(1, "hi", 0, 1)])
        XCTAssertEqual(decided.first?.words.first?.speaker, .unknown)
    }

    func testChangingSlotCount() {
        var attributor = SpeakerAttributor()
        // 0...1 s: one slot at 1.0. 1...2 s: two slots, slot1 at 0.9.
        _ = attributor.addFrames(SpeakerFrames(firstFrame: 0, slotCount: 1, probabilities: Array(repeating: 1.0, count: 100)))
        _ = attributor.addFrames(frames(firstFrame: 100, slot0: 0.2, slot1: 0.9))
        let labelled = attributor.label([
            segment(0, "second", 1, 2), segment(1, "whole", 0, 2),
        ])
        XCTAssertEqual(labelled[0].words.first?.speaker, .slot(1))
        // Over the whole word: slot0 averages (1.0 + 0.2)/2 = 0.6, slot1 (0 + 0.9)/2 = 0.45.
        XCTAssertEqual(labelled[1].words.first?.speaker, .slot(0))
    }

    func testWordLongerThanFrameWindowLabelledFromRetainedFrames() {
        var config = SpeakerAttributionConfig.default
        config.maxBufferedFrames = 100 // 1 second retained
        var attributor = SpeakerAttributor(config: config)
        _ = attributor.addFrames(frames(firstFrame: 0, seconds: 10, slot0: 0.9, slot1: 0.1))
        XCTAssertLessThanOrEqual(attributor.bufferedFrameCount, 100)
        // Labelled live from the retained frames: pruned frames are gone for
        // good, so this does not wait as pending.
        let labelled = attributor.label([segment(0, "long", 0, 10)])
        XCTAssertEqual(labelled.first?.words.first?.speaker, .slot(0))
        XCTAssertEqual(attributor.pendingSegmentCount, 0)
    }

    func testHeardSecondsAndActiveSlot() {
        var attributor = SpeakerAttributor()
        _ = attributor.addFrames(frames(firstFrame: 0, seconds: 1, slot0: 0.9, slot1: 0.1))
        _ = attributor.addFrames(frames(firstFrame: 100, seconds: 1, slot0: 0.1, slot1: 0.9))
        XCTAssertEqual(attributor.heardSeconds(forSlot: 0), 1.0, accuracy: 0.001)
        XCTAssertEqual(attributor.heardSeconds(forSlot: 1), 1.0, accuracy: 0.001)
        XCTAssertEqual(attributor.heardSeconds(forSlot: 2), 0)
        XCTAssertEqual(attributor.activeSlot, 1)
        XCTAssertEqual(attributor.activeSlot(at: 0.5), 0)
        XCTAssertEqual(attributor.activeSlot(at: 1.5), 1)
        XCTAssertNil(attributor.activeSlot(at: 9.0))
    }

    func testOverlapFramesCountHeardForBothSlots() {
        var attributor = SpeakerAttributor()
        _ = attributor.addFrames(frames(slot0: 0.9, slot1: 0.9))
        XCTAssertEqual(attributor.heardSeconds(forSlot: 0), 1.0, accuracy: 0.001)
        XCTAssertEqual(attributor.heardSeconds(forSlot: 1), 1.0, accuracy: 0.001)
    }

    func testRedeliveredFramesDoNotDoubleCountHeard() {
        var attributor = SpeakerAttributor()
        let batch = frames(slot0: 0.9, slot1: 0.1)
        _ = attributor.addFrames(batch)
        _ = attributor.addFrames(batch)
        XCTAssertEqual(attributor.heardSeconds(forSlot: 0), 1.0, accuracy: 0.001)
    }

    func testPendingTimesOutToUnknownWhenFramesAdvance() {
        var config = SpeakerAttributionConfig.default
        config.pendingTimeout = 2
        var attributor = SpeakerAttributor(config: config)
        _ = attributor.label([segment(0, "early", 0, 0.5)])
        // Frames arrive for t=10: the pending word is well past the timeout.
        let changed = attributor.addFrames(frames(firstFrame: 1000, seconds: 0.5, slot0: 0.9, slot1: 0.1))
        XCTAssertEqual(changed.map(\.id), [0])
        XCTAssertEqual(changed.first?.words.first?.speaker, .unknown)
        XCTAssertEqual(attributor.pendingSegmentCount, 0)
    }

    func testNonPendingWordsArePreserved() {
        var attributor = SpeakerAttributor()
        _ = attributor.addFrames(frames(slot0: 0.9, slot1: 0.1))
        let preset = TranscriptSegment(id: 0, words: [TranscriptWord(text: "hi", start: 0, end: 1, speaker: .slot(3))])
        let labelled = attributor.label([preset])
        XCTAssertEqual(labelled.first?.words.first?.speaker, .slot(3))
    }

    func testOnlyChangedSegmentsReturned() {
        var attributor = SpeakerAttributor()
        _ = attributor.label([segment(0, "a", 0, 1), segment(1, "b", 5, 6)])
        let changed = attributor.addFrames(frames(firstFrame: 0, slot0: 0.9, slot1: 0.1))
        XCTAssertEqual(changed.map(\.id), [0])
        XCTAssertEqual(attributor.pendingSegmentCount, 1)
    }

    func testEmptyAndMalformedFramesIgnored() {
        var attributor = SpeakerAttributor()
        XCTAssertEqual(attributor.addFrames(SpeakerFrames(firstFrame: 0, slotCount: 0, probabilities: [])), [])
        XCTAssertEqual(attributor.addFrames(SpeakerFrames(firstFrame: 0, slotCount: 2, probabilities: [])), [])
        XCTAssertEqual(attributor.bufferedFrameCount, 0)
        XCTAssertNil(attributor.activeSlot)
    }

    func testNaNProbabilitiesTreatedAsZero() {
        var attributor = SpeakerAttributor()
        _ = attributor.addFrames(SpeakerFrames(firstFrame: 0, slotCount: 2, probabilities: Array(repeating: Float.nan, count: 200)))
        let labelled = attributor.label([segment(0, "hi", 0, 1)])
        XCTAssertEqual(labelled.first?.words.first?.speaker, .unknown)
    }

    func testZeroDurationWordUsesContainingFrame() {
        var attributor = SpeakerAttributor()
        _ = attributor.addFrames(frames(slot0: 0.9, slot1: 0.1))
        let labelled = attributor.label([segment(0, "x", 0.5, 0.5)])
        XCTAssertEqual(labelled.first?.words.first?.speaker, .slot(0))
    }

    func testFramesOlderThanTheWindowAreIgnored() {
        var attributor = SpeakerAttributor(config: SpeakerAttributionConfig(maxBufferedFrames: 100))
        attributor.addFrames(SpeakerFrames(firstFrame: 0, slotCount: 1, probabilities: Array(repeating: 0.9, count: 500)))
        XCTAssertEqual(attributor.bufferedFrameCount, 100)
        attributor.addFrames(SpeakerFrames(firstFrame: 10, slotCount: 1, probabilities: Array(repeating: 0.9, count: 50)))
        XCTAssertEqual(attributor.bufferedFrameCount, 100)
        XCTAssertEqual(attributor.activeSlot, 0)
        XCTAssertNil(attributor.activeSlot(at: 0.2))
    }

    func testJumpFarAheadForgetsOldFrames() {
        var attributor = SpeakerAttributor(config: SpeakerAttributionConfig(maxBufferedFrames: 100))
        attributor.addFrames(SpeakerFrames(firstFrame: 0, slotCount: 1, probabilities: Array(repeating: 0.9, count: 50)))
        attributor.addFrames(SpeakerFrames(firstFrame: 10_000, slotCount: 1, probabilities: Array(repeating: 0.1, count: 10)))
        XCTAssertEqual(attributor.bufferedFrameCount, 10)
        XCTAssertNil(attributor.activeSlot)
        XCTAssertEqual(attributor.heardSeconds(forSlot: 0), 0.5, accuracy: 0.001)
    }
}
