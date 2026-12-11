import XCTest
@testable import IconiqCleanup
import IconiqCore

final class CleanupTaggerTests: XCTestCase {
    // MARK: Helpers

    private func segment(_ words: [String]) -> TranscriptSegment {
        TranscriptSegment(id: 1, words: words.enumerated().map { index, text in
            TranscriptWord(text: text, start: Double(index), end: Double(index) + 0.5)
        })
    }

    /// Scorer that keeps everything except the given atom indices, which get
    /// the given action state (3 = S_FILLER, 7 = S_RESTART).
    private func tagger(deleting deletions: [Int: Int]) -> CleanupTagger {
        CleanupTagger(scorer: { words, _, _ in
            var logits = (0..<words.count).map { _ in
                var row = CleanupLogits()
                row.action[0] = 20
                row.casing[0] = 20
                row.span[0] = 20
                return row
            }
            for (index, state) in deletions where words.indices.contains(index) {
                logits[index].action = [Float](repeating: -20, count: 15)
                logits[index].action[state] = 20
            }
            return (logits, try CleanupCoreTests.testConfig())
        })
    }

    // MARK: Mapping

    func testFillerMapsToWordIndex() async throws {
        let tagger = tagger(deleting: [2: 3])
        let hidden = try await tagger.hiddenWords(
            in: segment(["We", "can,", "uh,", "ship"]), engine: .apple
        )
        XCTAssertEqual(hidden, [2])
    }

    func testAllKeepReturnsEmpty() async throws {
        let tagger = tagger(deleting: [:])
        let hidden = try await tagger.hiddenWords(
            in: segment(["the", "derivative", "of", "x", "squared"]), engine: .nemotron
        )
        XCTAssertEqual(hidden, [])
    }

    func testWordWithPartiallyDeletedAtomsStaysVisible() async throws {
        // One transcript word atomizes to So / um / the; deleting only the
        // middle atom must not hide the word.
        let partial = tagger(deleting: [1: 3])
        let hiddenPartial = try await partial.hiddenWords(
            in: segment(["So—um—the", "derivative", "rises"]), engine: .apple
        )
        XCTAssertEqual(hiddenPartial, [])

        let whole = tagger(deleting: [0: 3, 1: 3, 2: 3])
        let hiddenWhole = try await whole.hiddenWords(
            in: segment(["So—um—the", "derivative", "rises"]), engine: .apple
        )
        XCTAssertEqual(hiddenWhole, [0])
    }

    func testEmptySegmentReturnsEmpty() async throws {
        let tagger = tagger(deleting: [0: 3])
        let hidden = try await tagger.hiddenWords(in: segment([]), engine: .apple)
        XCTAssertEqual(hidden, [])
    }

    // MARK: Iconiq safety rules

    func testNegationsAreNeverHidden() async throws {
        // Model wants to delete "not" and the first "no".
        let tagger = tagger(deleting: [1: 3, 3: 7])
        let hidden = try await tagger.hiddenWords(
            in: segment(["do", "not", "divide", "no"]), engine: .apple
        )
        XCTAssertFalse(hidden.contains(1), "not must survive")
        XCTAssertFalse(hidden.contains(3), "no must survive")
    }

    func testNumbersAreNeverHidden() async throws {
        let digits = tagger(deleting: [1: 3])
        let hiddenDigits = try await digits.hiddenWords(
            in: segment(["value", "42", "rises", "now"]), engine: .apple
        )
        XCTAssertEqual(hiddenDigits, [])

        let spelled = tagger(deleting: [1: 3])
        let hiddenSpelled = try await spelled.hiddenWords(
            in: segment(["is", "two", "x", "here"]), engine: .apple
        )
        XCTAssertEqual(hiddenSpelled, [])
    }

    func testOnlyCopyOfContentWordSurvivesRestartDeletion() async throws {
        // "derivative" deleted as a restart, but it occurs once: keep it.
        let onlyCopy = tagger(deleting: [1: 7])
        let hiddenOnly = try await onlyCopy.hiddenWords(
            in: segment(["the", "derivative", "rises", "fast"]), engine: .apple
        )
        XCTAssertEqual(hiddenOnly, [])

        // duplicated "the": first copy may hide because the second survives.
        let duplicate = tagger(deleting: [0: 7])
        let hiddenDup = try await duplicate.hiddenWords(
            in: segment(["the", "the", "derivative", "rises"]), engine: .apple
        )
        XCTAssertEqual(hiddenDup, [0])
    }

    func testHidingMoreThanHalfReturnsEmpty() async throws {
        let tagger = tagger(deleting: [0: 3, 1: 3, 2: 3])
        let hidden = try await tagger.hiddenWords(
            in: segment(["um", "uh", "well", "derivative"]), engine: .apple
        )
        XCTAssertEqual(hidden, [])
    }

    func testProtectedCamelCaseRestartIsRestoredByHexSafety() async throws {
        // B_RESTART(8) + E_RESTART(10) over "I useState now" deleting atoms
        // 0...1; Hex safety vetoes because useState is surface-locked.
        let tagger = CleanupTagger(scorer: { words, _, _ in
            var logits = (0..<words.count).map { _ in
                var row = CleanupLogits()
                row.action[0] = 20
                return row
            }
            logits[0].action = [Float](repeating: -20, count: 15)
            logits[0].action[8] = 20
            logits[1].action = [Float](repeating: -20, count: 15)
            logits[1].action[10] = 20
            return (logits, try CleanupCoreTests.testConfig())
        })
        let hidden = try await tagger.hiddenWords(
            in: segment(["I", "useState", "now", "please"]), engine: .apple
        )
        XCTAssertEqual(hidden, [])
    }

    func testRewriteHeadsAreIgnored() async throws {
        // Wild case/span/punct projections with all-KEEP actions hide nothing.
        let tagger = CleanupTagger(scorer: { words, _, _ in
            var logits = (0..<words.count).map { _ in
                var row = CleanupLogits()
                row.action[0] = 20
                row.casing[3] = 20 // ALL_CAPS
                row.span[1] = 20 // B_NUMBER
                row.left[0] = 99
                row.right[0] = -99
                return row
            }
            _ = logits
            return (logits, try CleanupCoreTests.testConfig())
        })
        let hidden = try await tagger.hiddenWords(
            in: segment(["two", "hundred", "rises"]), engine: .apple
        )
        XCTAssertEqual(hidden, [])
    }

    func testMissingModelReturnsEmptyAndPrepareThrows() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("iconiq-cleanup-missing-\(UUID().uuidString)", isDirectory: true)
        let tagger = CleanupTagger(modelDirectory: dir)
        let hidden = try? await tagger.hiddenWords(
            in: segment(["um", "the", "derivative", "rises"]), engine: .apple
        )
        XCTAssertEqual(hidden, [])
        do {
            try await tagger.prepare()
            XCTFail("prepare must throw when the model is missing")
        } catch let error as SpeechError {
            XCTAssertEqual(error, .modelMissing)
        } catch {
            XCTFail("expected SpeechError.modelMissing, got \(error)")
        }
    }

    // MARK: Window stitching (ported Hex golden case)

    func testScoreWordsCentralStitching() throws {
        let bpe = try ByteLevelBpeTokenizer.fromJSON(CleanupCoreTests.tinyTokenizerJSON())
        var config = try CleanupCoreTests.testConfig(prefixTokens: true)
        config.maxSeqLen = 36

        let words = Array(repeating: "hello", count: 64)
        var windowRuns = 0
        var seenFirstWindowPrefix: [Int32] = []
        let stitched = try CleanupTagger.scoreWords(
            words,
            tokenizer: bpe,
            config: config,
            asr: .apple,
            casual: true
        ) { ids in
            if windowRuns == 0 {
                seenFirstWindowPrefix = Array(ids.prefix(3))
            }
            windowRuns += 1
            return CleanupRuntimeConfig.widths.enumerated().map { headIndex, width in
                var flat = [Float](repeating: 0, count: ids.count * width)
                if headIndex == 0 {
                    for position in 0..<ids.count {
                        flat[position * width] = Float(position)
                    }
                }
                return flat
            }
        }

        let appleID = try bpe.prefixID("<asr:apple>")
        let casualID = try bpe.prefixID("<style:casual>")
        XCTAssertEqual(seenFirstWindowPrefix, [Int32(bpe.clsID), appleID, casualID])
        XCTAssertEqual(windowRuns, 3)
        XCTAssertEqual(stitched.count, 64)
        XCTAssertEqual(stitched[23].action[0], 26)
        XCTAssertEqual(stitched[24].action[0], 11)
        XCTAssertEqual(stitched[40].action[0], 11)
    }
}
