import XCTest
@testable import IconiqCleanup

final class CleanupCoreTests: XCTestCase {
    // Fixture builders ported from Hex's CleanupV3Tests (MIT).

    static func fixtureJSON(
        prefixTokens: Bool = false,
        deleteOpeners: Bool = true,
        minPunctEditProb: Double = 0.5
    ) -> String {
        let zeros15 = "[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0]"
        let trans15 = "[" + Array(repeating: zeros15, count: 15).joined(separator: ",") + "]"
        let zeros131 = "[" + Array(repeating: "0", count: 131).joined(separator: ",") + "]"
        let weight9x131 = "[" + Array(repeating: zeros131, count: 9).joined(separator: ",") + "]"
        return """
        {
          "schema_version": 3,
          "max_seq_len": 512,
          "expected_folded_matmuls": 45,
          "prefix_tokens": \(prefixTokens ? "true" : "false"),
          "action_crf": {"start": \(zeros15), "end": \(zeros15), "trans": \(trans15)},
          "punct_pair": {"weight": \(weight9x131), "bias": [0,0,0,0,0,0,0,0,0]},
          "decode": {"delete_openers": \(deleteOpeners ? "true" : "false"), "min_punct_edit_prob": \(minPunctEditProb)},
          "schema": {
            "heads": {
              "action": ["KEEP","B_OPENER","I_OPENER","S_FILLER","B_FILLER","I_FILLER","E_FILLER","S_RESTART","B_RESTART","I_RESTART","E_RESTART","B_REPARANDUM","I_REPARANDUM","B_CUE","I_CUE"],
              "punct_edit": ["KEEP_RAW","STRIP_PUNCT","SET_COMMA","SET_PERIOD","SET_QUESTION","SET_EXCLAMATION","SET_COLON","SET_NEWLINE","SET_BULLET"],
              "case_edit": ["KEEP_RAW","CAP_FIRST","LOWER_FIRST","ALL_CAPS"],
              "span": ["O","B_NUMBER","I_NUMBER","B_EMAIL","I_EMAIL","B_URL","I_URL","B_CODE","I_CODE","B_UNIT","I_UNIT"]
            }
          }
        }
        """
    }

    static func testConfig(prefixTokens: Bool = false) throws -> CleanupRuntimeConfig {
        try CleanupRuntimeConfig.parse(fixtureJSON(prefixTokens: prefixTokens))
    }

    static func tinyTokenizerJSON(prefixSpace: Bool = false, includePrefixTokens: Bool = true) throws -> String {
        var vocab: [String: Int] = [:]
        for (id, scalar) in ByteLevelBpeTokenizer.byteChars.enumerated() {
            vocab[String(scalar)] = id
        }
        var addedTokens: [[String: Any]] = []
        var nextID = 256
        for token in ["he", "hel", "lo", "hello"] {
            vocab[token] = nextID
            nextID += 1
        }
        for special in ["[CLS]", "[SEP]", "[MASK]"] {
            vocab[special] = nextID
            addedTokens.append(["id": nextID, "content": special])
            nextID += 1
        }
        if includePrefixTokens {
            for prefix in CleanupRuntimeConfig.requiredPrefixTokens {
                vocab[prefix] = nextID
                addedTokens.append(["id": nextID, "content": prefix])
                nextID += 1
            }
        }
        let payload: [String: Any] = [
            "added_tokens": addedTokens,
            "normalizer": ["type": "NFC"],
            "pre_tokenizer": [
                "type": "ByteLevel",
                "add_prefix_space": prefixSpace,
                "use_regex": true,
            ],
            "model": [
                "type": "BPE",
                "vocab": vocab,
                "merges": [["h", "e"], "he l", ["l", "o"], ["hel", "lo"]],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Atoms

    func testAtomsSplitLosslesslyAcrossCJKUrlsEmailsFlagsAndDashes() {
        let cjk = CleanupAtoms("  你好，world—um  ")
        XCTAssertEqual(cjk.leading, "  ")
        XCTAssertEqual(cjk.items.map(\.core), ["你", "好", "，", "world", "um"])
        XCTAssertEqual(cjk.items.map(\.trailingSep), ["", "", "", "—", "  "])
        XCTAssertEqual(cjk.modelWords(), ["你", "好", "，", "world—", "um"])

        let opaque = CleanupAtoms("--no-verify https://x.test/a--b a@b--c.io word--next")
        XCTAssertEqual(
            opaque.items.map(\.core),
            ["--no-verify", "https://x.test/a--b", "a@b--c.io", "word", "next"]
        )
        XCTAssertEqual(opaque.items[3].trailingSep, "--")

        for sample in [
            "",
            "   \t  ",
            "  So—um—the “useState”\t",
            "中文 and English。",
            "--no-verify  https://x.test/a--b",
            "“hi,” she said.",
        ] {
            let atoms = CleanupAtoms(sample)
            let rebuilt = atoms.leading + atoms.items.map { $0.core + $0.trailingSep }.joined()
            XCTAssertEqual(rebuilt, sample)
        }
    }

    // MARK: Tokenizer

    func testBpeTokenizerGoldenCases() throws {
        let bpe = try ByteLevelBpeTokenizer.fromJSON(Self.tinyTokenizerJSON())
        XCTAssertEqual(bpe.encodeWord("hello"), [259])
        XCTAssertEqual(bpe.encodeWord("helo"), [257, UInt32(UInt8(ascii: "o"))])
        XCTAssertEqual(
            bpe.encodeWord("hello's,"),
            [259, UInt32(UInt8(ascii: "'")), UInt32(UInt8(ascii: "s")), UInt32(UInt8(ascii: ","))]
        )
        XCTAssertEqual(bpe.encodeWord("e\u{301}"), [0xC3, 0xA9])
        XCTAssertEqual(bpe.encodeWord("hello[MASK]lo"), [259, 262, 258])

        XCTAssertThrowsError(try ByteLevelBpeTokenizer.fromJSON(Self.tinyTokenizerJSON(prefixSpace: true)))
        XCTAssertThrowsError(try ByteLevelBpeTokenizer.fromJSON("{}"))
        XCTAssertThrowsError(try ByteLevelBpeTokenizer.fromJSON(Self.tinyTokenizerJSON(includePrefixTokens: false)).prefixID("<asr:apple>"))
    }

    func testOverlappingWindowsCarryPrefixAndOverlap() throws {
        let bpe = try ByteLevelBpeTokenizer.fromJSON(Self.tinyTokenizerJSON())
        let appleID = try bpe.prefixID("<asr:apple>")
        let casualID = try bpe.prefixID("<style:casual>")
        let words = Array(repeating: "hello", count: 64)
        let windows = bpe.overlapping(
            words: words,
            maxTokens: 36,
            prefix: [appleID, casualID],
            overlap: 16
        )
        XCTAssertEqual(windows.map(\.wordRange), [0..<32, 16..<48, 32..<64])
        XCTAssertEqual(Array(windows[0].inputIDs.prefix(3)), [Int32(bpe.clsID), appleID, casualID])
        XCTAssertEqual(windows[0].firstTokenPositions.first, 3)
        XCTAssertEqual(windows[0].inputIDs.last, Int32(bpe.sepID))
        XCTAssertEqual(windows[0].inputIDs.count, 36)
    }

    // MARK: Config & CRF

    func testSchema3ConfigValidation() throws {
        let config = try Self.testConfig()
        XCTAssertEqual(config.expectedFoldedMatmuls, 45)
        XCTAssertEqual(CleanupAsrKind(engine: .apple), .apple)
        XCTAssertEqual(CleanupAsrKind(engine: .nemotron), .qwen3)
        XCTAssertFalse(CleanupAsrKind.parakeet.punctuated)
        XCTAssertTrue(CleanupAsrKind.apple.punctuated)
        XCTAssertTrue(CleanupAsrKind.qwen3.punctuated)

        for (from, to) in [
            ("\"schema_version\": 3", "\"schema_version\": 4"),
            ("B_OPENER", "DELETE_OPENER"),
            ("\"max_seq_len\": 512", "\"max_seq_len\": 2"),
        ] {
            XCTAssertThrowsError(try CleanupRuntimeConfig.parse(Self.fixtureJSON().replacingOccurrences(of: from, with: to)))
        }
        XCTAssertThrowsError(try CleanupLogits.fromHeads([[Float](repeating: 0, count: 15)], count: 1))
        let validHeads = CleanupRuntimeConfig.widths.map { [Float](repeating: 0, count: 2 * $0) }
        XCTAssertEqual(try CleanupLogits.fromHeads(validHeads, count: 2).count, 2)
        var nanHeads = validHeads
        nanHeads[0][0] = .nan
        XCTAssertThrowsError(try CleanupLogits.fromHeads(nanHeads, count: 2))
    }

    func testSpanCRFGatingByJointPosterior() throws {
        let crf = CleanupActionCRF.actionCRF(CleanupActionCRF.zeros(size: 15), keepBias: 0)
        var e1 = [Float](repeating: -20, count: 15)
        var e2 = [Float](repeating: -20, count: 15)
        e1[0] = 0
        e1[4] = 0.2
        e2[0] = 0
        e2[6] = 0.2
        XCTAssertEqual(crf.viterbi([e1, e2]), [4, 6])
        XCTAssertEqual(crf.gated([e1, e2], floor: 0.70), [0, 0], "below joint posterior floor reverts whole span")
        XCTAssertEqual(crf.gated([e1, e2], floor: 0.55), [4, 6], "above joint posterior floor keeps whole span")
    }
}
