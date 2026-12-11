import Foundation
import XCTest
@testable import IconiqCore

final class SegmentBuilderTests: XCTestCase {
    private func word(_ text: String, _ start: TimeInterval, _ end: TimeInterval) -> TranscriptWord {
        TranscriptWord(text: text, start: start, end: end)
    }

    func testIDsIncreaseByOneFromStartID() {
        var builder = SegmentBuilder(startID: 7)
        var ids: [Int] = []
        ids += builder.append(word("One.", 0, 0.4)).map(\.id)
        ids += builder.append(word("Two.", 0.5, 0.9)).map(\.id)
        ids += builder.flush().map(\.id)
        XCTAssertEqual(ids, [7, 8])
        XCTAssertEqual(builder.nextID, 9)
    }

    func testClosesAtSentenceEndPunctuation() {
        var builder = SegmentBuilder()
        XCTAssertEqual(builder.append(word("Hello", 0, 0.3)), [])
        let closed = builder.append(word("world.", 0.3, 0.7))
        XCTAssertEqual(closed.map(\.text), ["Hello world."])
        XCTAssertEqual(builder.pendingWordCount, 0)
        XCTAssertEqual(builder.append(word("Again!", 0.8, 1.1)).map(\.text), ["Again!"])
        XCTAssertEqual(builder.append(word("Really?", 1.2, 1.5)).map(\.text), ["Really?"])
    }

    func testClosesAtSentenceEndWithClosingQuote() {
        var builder = SegmentBuilder()
        _ = builder.append(word("She", 0, 0.2))
        let closed = builder.append(word("said \"hi.\"", 0.2, 0.8))
        XCTAssertEqual(closed.count, 1)
    }

    func testNoCloseOnAbbreviationInternalPeriod() {
        // "e.g" has no trailing period in a token split by spaces/word timings.
        var builder = SegmentBuilder()
        _ = builder.append(word("Use", 0, 0.2))
        XCTAssertEqual(builder.append(word("e.g", 0.2, 0.4)), [])
    }

    func testClosesAfterFortyWords() {
        var builder = SegmentBuilder()
        var closed: [TranscriptSegment] = []
        for i in 0..<40 {
            closed += builder.append(word("w\(i)", Double(i) * 0.3, Double(i) * 0.3 + 0.2))
        }
        XCTAssertEqual(closed.count, 1)
        XCTAssertEqual(closed.first?.words.count, 40)
        // The 41st word starts a new segment.
        _ = builder.append(word("w40", 12.0, 12.2))
        XCTAssertEqual(builder.pendingWordCount, 1)
        XCTAssertEqual(builder.flush().first?.id, 1)
    }

    func testClosesAtPauseOverThreshold() {
        var builder = SegmentBuilder()
        _ = builder.append(word("Before", 0, 0.5))
        let closed = builder.append(word("After", 3.0, 3.5)) // 2.5 s gap
        XCTAssertEqual(closed.map(\.text), ["Before"])
        XCTAssertEqual(builder.pendingWords.map(\.text), ["After"])
    }

    func testNoCloseAtPauseExactlyOnePointTwoSeconds() {
        var builder = SegmentBuilder()
        _ = builder.append(word("Before", 0, 0.5))
        // Gap is exactly 1.2 s, which is not "over 1.2 s".
        XCTAssertEqual(builder.append(word("After", 1.7, 2.0)), [])
        XCTAssertEqual(builder.pendingWordCount, 2)
    }

    func testPauseAndSentenceEndCanCloseTwoSegmentsInOneAppend() {
        var builder = SegmentBuilder(startID: 10)
        _ = builder.append(word("Old", 0, 0.4))
        let closed = builder.append(word("New.", 5, 5.4))
        XCTAssertEqual(closed.map(\.id), [10, 11])
        XCTAssertEqual(closed.map(\.text), ["Old", "New."])
    }

    func testFlushEmptyIsEmpty() {
        var builder = SegmentBuilder()
        XCTAssertEqual(builder.flush(), [])
    }

    func testFlushOlderThanFiveSeconds() {
        var builder = SegmentBuilder()
        _ = builder.append(word("Stale", 0, 0.4))
        _ = builder.append(word("words", 0.4, 0.8))
        XCTAssertEqual(builder.flushOlderThan(4.9), [])
        let flushed = builder.flushOlderThan(5.0)
        XCTAssertEqual(flushed.map(\.text), ["Stale words"])
        XCTAssertEqual(builder.pendingWordCount, 0)
    }

    func testFlushOlderThanUsesOldestPendingWord() {
        var builder = SegmentBuilder()
        _ = builder.append(word("First", 10, 11.5))
        _ = builder.append(word("Second", 12, 12.4))
        XCTAssertEqual(builder.flushOlderThan(14.9), []) // oldest is 4.9 s old
        XCTAssertEqual(builder.flushOlderThan(15).map(\.text), ["First Second"])
    }

    func testAppendContentsOf() {
        var builder = SegmentBuilder()
        let closed = builder.append(contentsOf: [word("One.", 0, 0.3), word("Two.", 0.4, 0.7)])
        XCTAssertEqual(closed.map(\.text), ["One.", "Two."])
    }

    func testNegativeAndOverlappingTimesDoNotClose() {
        var builder = SegmentBuilder()
        _ = builder.append(word("A", 2, 2.5))
        XCTAssertEqual(builder.append(word("B", 1.0, 1.4)), []) // out of order start
        XCTAssertEqual(builder.pendingWordCount, 2)
    }
}
