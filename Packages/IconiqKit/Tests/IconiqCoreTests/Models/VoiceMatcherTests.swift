import Foundation
import XCTest
@testable import IconiqCore

final class VoiceMatcherTests: XCTestCase {
    private func voice(_ name: String, _ embedding: [Float]) -> VoiceProfile {
        VoiceProfile(name: name, embedding: embedding)
    }

    func testCosineBasics() {
        XCTAssertEqual(VoiceMatcher.cosineSimilarity([1, 0], [1, 0]) ?? -99, 1, accuracy: 1e-6)
        XCTAssertEqual(VoiceMatcher.cosineSimilarity([1, 0], [0, 1]) ?? -99, 0, accuracy: 1e-6)
        XCTAssertEqual(VoiceMatcher.cosineSimilarity([1, 0], [-1, 0]) ?? -99, -1, accuracy: 1e-6)
        XCTAssertEqual(VoiceMatcher.cosineSimilarity([2, 0], [3, 0]) ?? -99, 1, accuracy: 1e-6)
        // 45 degrees.
        XCTAssertEqual(VoiceMatcher.cosineSimilarity([1, 1], [1, 0]) ?? -99, Float(0.70710678), accuracy: 1e-5)
    }

    func testCosineInvalidInputs() {
        XCTAssertNil(VoiceMatcher.cosineSimilarity([], []))
        XCTAssertNil(VoiceMatcher.cosineSimilarity([], [1]))
        XCTAssertNil(VoiceMatcher.cosineSimilarity([1, 2], [1]))
        XCTAssertNil(VoiceMatcher.cosineSimilarity([0, 0], [1, 1]))
        XCTAssertNil(VoiceMatcher.cosineSimilarity([1, 1], [0, 0]))
        XCTAssertNil(VoiceMatcher.cosineSimilarity([Float.nan, 1], [1, 1]))
        XCTAssertNil(VoiceMatcher.cosineSimilarity([Float.infinity, 1], [1, 1]))
    }

    func testBestMatchSingleVoiceAboveThreshold() {
        let lecturer = voice("Lecturer", [1, 0])
        let match = VoiceMatcher.bestMatch(embedding: [1, 0.1], among: [lecturer])
        XCTAssertEqual(match?.id, lecturer.id)
    }

    func testBelowThresholdReturnsNil() {
        // Cosine of [1,0] vs [0.4, sqrt(1-0.16)...] is 0.4 < 0.55.
        let off = voice("Off", [0.4, 0.9165])
        XCTAssertNil(VoiceMatcher.bestMatch(embedding: [1, 0], among: [off]))
    }

    func testMarginRequired() {
        // Best cosine 1.0, second ~0.97: margin ~0.03 < 0.08, so nil.
        let best = voice("Best", [1, 0])
        let close = voice("Close", [0.97, 0.2431])
        XCTAssertNil(VoiceMatcher.bestMatch(embedding: [1, 0], among: [close, best]))
    }

    func testMarginSatisfied() {
        let best = voice("Best", [1, 0])
        let other = voice("Other", [0.5, 0.866])
        let match = VoiceMatcher.bestMatch(embedding: [1, 0], among: [other, best])
        XCTAssertEqual(match?.id, best.id)
    }

    func testTieReturnsNil() {
        let a = voice("A", [1, 0])
        let b = voice("B", [1, 0])
        XCTAssertNil(VoiceMatcher.bestMatch(embedding: [1, 0], among: [a, b]))
    }

    func testEmptyInputsReturnNil() {
        XCTAssertNil(VoiceMatcher.bestMatch(embedding: [1, 0], among: []))
        XCTAssertNil(VoiceMatcher.bestMatch(embedding: [], among: [voice("A", [1])]))
        XCTAssertNil(VoiceMatcher.bestMatch(embedding: [0, 0], among: [voice("A", [1, 0])]))
    }

    func testMismatchedLengthVoicesSkipped() {
        let wrong = voice("Wrong", [1])
        let right = voice("Right", [1, 0])
        let match = VoiceMatcher.bestMatch(embedding: [1, 0], among: [wrong, right])
        XCTAssertEqual(match?.id, right.id)
        XCTAssertNil(VoiceMatcher.bestMatch(embedding: [1, 0], among: [wrong]))
    }

    func testCustomConfigThresholds() {
        let config = VoiceMatchConfig(minimumCosine: 0.9, minimumMargin: 0.01)
        let near = voice("Near", [1, 0.2]) // cosine ~0.98
        XCTAssertEqual(VoiceMatcher.bestMatch(embedding: [1, 0], among: [near], config: config)?.id, near.id)
        let configStrict = VoiceMatchConfig(minimumCosine: 0.99, minimumMargin: 0.01)
        XCTAssertNil(VoiceMatcher.bestMatch(embedding: [1, 0], among: [near], config: configStrict))
    }

    func testDefaultConfigValues() {
        XCTAssertEqual(VoiceMatchConfig.default.minimumCosine, 0.55)
        XCTAssertEqual(VoiceMatchConfig.default.minimumMargin, 0.08)
    }
}
