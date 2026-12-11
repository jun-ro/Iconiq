import XCTest
@testable import IconiqCore

final class WordErrorRateTests: XCTestCase {

    func testIdenticalTranscriptsHaveZeroError() {
        let result = WordErrorRate.compute(
            reference: "The quick brown fox jumps over the lazy dog.",
            hypothesis: "the quick brown fox jumps over the lazy dog")
        XCTAssertEqual(result.rate, 0, accuracy: 0.0001)
        XCTAssertEqual(result.substitutions, 0)
        XCTAssertEqual(result.deletions, 0)
        XCTAssertEqual(result.insertions, 0)
        XCTAssertEqual(result.referenceWordCount, 9)
    }

    func testSubstitution() {
        let result = WordErrorRate.compute(
            reference: "the cat sat on the mat",
            hypothesis: "the cat sat on the hat")
        XCTAssertEqual(result.substitutions, 1)
        XCTAssertEqual(result.deletions, 0)
        XCTAssertEqual(result.insertions, 0)
        XCTAssertEqual(result.rate, 1.0 / 6.0, accuracy: 0.0001)
    }

    func testDeletion() {
        let result = WordErrorRate.compute(
            reference: "one two three four",
            hypothesis: "one three four")
        XCTAssertEqual(result.deletions, 1)
        XCTAssertEqual(result.rate, 0.25, accuracy: 0.0001)
    }

    func testInsertion() {
        let result = WordErrorRate.compute(
            reference: "one two three",
            hypothesis: "one two three four")
        XCTAssertEqual(result.insertions, 1)
        XCTAssertEqual(result.rate, 1.0 / 3.0, accuracy: 0.0001)
    }

    func testMixedErrors() {
        // "a b c d e" -> "a x c e f": substitute b->x, delete d, insert f = 3 errors / 5 words.
        let result = WordErrorRate.compute(
            reference: "a b c d e",
            hypothesis: "a x c e f")
        XCTAssertEqual(result.substitutions + result.deletions + result.insertions, 3)
        XCTAssertEqual(result.rate, 0.6, accuracy: 0.0001)
    }

    func testEmptyReferenceWithEmptyHypothesis() {
        let result = WordErrorRate.compute(reference: "", hypothesis: "")
        XCTAssertEqual(result.rate, 0, accuracy: 0.0001)
        XCTAssertEqual(result.referenceWordCount, 0)
    }

    func testEmptyReferenceWithNonEmptyHypothesis() {
        let result = WordErrorRate.compute(reference: "  ", hypothesis: "hello")
        XCTAssertEqual(result.rate, 1, accuracy: 0.0001)
        XCTAssertEqual(result.insertions, 1)
    }

    func testEmptyHypothesisDeletesEverything() {
        let result = WordErrorRate.compute(reference: "one two three", hypothesis: "")
        XCTAssertEqual(result.deletions, 3)
        XCTAssertEqual(result.rate, 1, accuracy: 0.0001)
    }

    func testPunctuationCaseAndWhitespaceAreNormalized() {
        XCTAssertEqual(WordErrorRate.normalize("Hello,  WORLD! It's 3.5 acres."), ["hello", "world", "it", "s", "3", "5", "acres"])
        let result = WordErrorRate.compute(reference: "Hello, world!", hypothesis: " hello   WORLD ")
        XCTAssertEqual(result.rate, 0, accuracy: 0.0001)
    }
}
