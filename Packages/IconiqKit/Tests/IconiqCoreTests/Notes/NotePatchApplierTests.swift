import XCTest
@testable import IconiqCore

final class NotePatchApplierTests: XCTestCase {
    private var base: LectureNotes {
        LectureNotes(title: "Old", revision: 2, sections: [
            NoteSection(id: "s1", title: "Intro", bullets: [
                NoteBullet(id: "b1", text: "First fact.", sources: [0]),
                NoteBullet(id: "b2", text: "Second fact.", sources: [1]),
            ]),
        ], coveredThrough: 1)
    }

    private func apply(
        _ ops: [NoteOp], to notes: LectureNotes? = nil, baseRevision: Int = 2,
        valid: Set<Int> = [0, 1, 2, 3], coveredThrough: Int = 3
    ) throws -> LectureNotes {
        try NotePatchApplier.apply(
            NotePatch(baseRevision: baseRevision, ops: ops),
            to: notes ?? base, validSourceIDs: valid, coveredThrough: coveredThrough
        )
    }

    private func expectError(_ ops: [NoteOp], _ expected: NotePatchError, baseRevision: Int = 2, valid: Set<Int> = [0, 1, 2, 3]) {
        XCTAssertThrowsError(try apply(ops, baseRevision: baseRevision, valid: valid)) { error in
            XCTAssertEqual(error as? NotePatchError, expected)
        }
    }

    func testAppliesAllOpsInOrderAndRaisesRevisionAndWatermark() throws {
        let result = try apply([
            NoteOp(op: .setTitle, text: "Cells"),
            NoteOp(op: .appendSection, id: "s2", text: "Details"),
            NoteOp(op: .appendBullet, section: "s2", id: "b3", text: "A detail.", sources: [2, 3]),
            NoteOp(op: .replaceBullet, id: "b1", text: "First fact, corrected.", sources: [2]),
            NoteOp(op: .removeBullet, id: "b2"),
        ])
        XCTAssertEqual(result.revision, 3)
        XCTAssertEqual(result.coveredThrough, 3)
        XCTAssertEqual(result.title, "Cells")
        XCTAssertEqual(result.sections.map(\.id), ["s1", "s2"])
        XCTAssertEqual(result.sections[0].bullets.map(\.id), ["b1"])
        XCTAssertEqual(result.sections[0].bullets[0].text, "First fact, corrected.")
        XCTAssertEqual(result.sections[0].bullets[0].sources, [2])
        XCTAssertEqual(result.sections[1].title, "Details")
        XCTAssertEqual(result.sections[1].bullets[0].sources, [2, 3])
    }

    func testReplaceWithoutSourcesKeepsExistingSources() throws {
        let result = try apply([NoteOp(op: .replaceBullet, id: "b1", text: "Revised.")])
        XCTAssertEqual(result.sections[0].bullets[0].sources, [0])
    }

    func testReplaceMayKeepSourcesFromAnEarlierPass() throws {
        let op = NoteOp(op: .replaceBullet, id: "b1", text: "Merged.", sources: [0, 5])
        let result = try apply([op], valid: [5], coveredThrough: 5)
        XCTAssertEqual(result.sections[0].bullets[0].sources, [0, 5])
        expectError([NoteOp(op: .replaceBullet, id: "b1", text: "Merged.", sources: [1])], .unknownSource(1), valid: [5])
    }

    func testEmptyOpsIsValidNoOpAcknowledgement() throws {
        let result = try apply([])
        XCTAssertEqual(result.revision, 3)
        XCTAssertEqual(result.coveredThrough, 3)
        XCTAssertEqual(result.sections, base.sections)
    }

    func testBulletRemovedThenReAddedInSamePatch() throws {
        let result = try apply([
            NoteOp(op: .removeBullet, id: "b1"),
            NoteOp(op: .appendBullet, section: "s1", id: "b1", text: "Replacement.", sources: [2]),
        ])
        XCTAssertEqual(result.sections[0].bullets.map(\.text), ["Second fact.", "Replacement."])
    }

    func testTextIsTrimmed() throws {
        let result = try apply([NoteOp(op: .setTitle, text: "  Cells  ")])
        XCTAssertEqual(result.title, "Cells")
    }

    func testWrongBaseRevisionRejected() {
        expectError([NoteOp(op: .setTitle, text: "X")], .revisionMismatch(expected: 2, got: 1), baseRevision: 1)
        expectError([], .revisionMismatch(expected: 2, got: 3), baseRevision: 3)
    }

    func testUnknownSectionRejected() {
        expectError(
            [NoteOp(op: .appendBullet, section: "nope", id: "b9", text: "Fact.", sources: [2])],
            .unknownSection("nope")
        )
        expectError(
            [NoteOp(op: .replaceBullet, section: "nope", id: "b1", text: "Fact.")],
            .unknownSection("nope")
        )
    }

    func testUnknownBulletRejected() {
        expectError([NoteOp(op: .replaceBullet, id: "nope", text: "Fact.")], .unknownBullet("nope"))
        expectError([NoteOp(op: .removeBullet, section: "s1", id: "nope")], .unknownBullet("nope"))
    }

    func testBulletInWrongSectionRejected() {
        let notes = LectureNotes(title: "", revision: 2, sections: [
            NoteSection(id: "s1", title: "One", bullets: [NoteBullet(id: "b1", text: "Fact.", sources: [0])]),
            NoteSection(id: "s2", title: "Two", bullets: []),
        ], coveredThrough: 0)
        XCTAssertThrowsError(try apply([NoteOp(op: .replaceBullet, section: "s2", id: "b1", text: "X.")], to: notes)) { error in
            XCTAssertEqual(error as? NotePatchError, .unknownBullet("b1"))
        }
    }

    func testDuplicateIDsRejected() {
        expectError([NoteOp(op: .appendSection, id: "s1", text: "Again")], .duplicateID("s1"))
        expectError(
            [NoteOp(op: .appendBullet, section: "s1", id: "b1", text: "Dup.", sources: [2])],
            .duplicateID("b1")
        )
        expectError([
            NoteOp(op: .appendBullet, section: "s1", id: "b9", text: "One.", sources: [2]),
            NoteOp(op: .appendBullet, section: "s1", id: "b9", text: "Two.", sources: [3]),
        ], .duplicateID("b9"))
        expectError([
            NoteOp(op: .appendSection, id: "s9", text: "One"),
            NoteOp(op: .appendSection, id: "s9", text: "Two"),
        ], .duplicateID("s9"))
    }

    func testMissingFieldsRejected() {
        expectError([NoteOp(op: .setTitle)], .missingField("text"))
        expectError([NoteOp(op: .appendSection, text: "Title")], .missingField("id"))
        expectError([NoteOp(op: .appendSection, id: "s9")], .missingField("text"))
        expectError([NoteOp(op: .appendBullet, id: "b9", text: "Fact.", sources: [2])], .missingField("section"))
        expectError([NoteOp(op: .appendBullet, section: "s1", text: "Fact.", sources: [2])], .missingField("id"))
        expectError([NoteOp(op: .appendBullet, section: "s1", id: "b9", sources: [2])], .missingField("text"))
        expectError([NoteOp(op: .appendBullet, section: "s1", id: "b9", text: "Fact.")], .missingField("sources"))
        expectError([NoteOp(op: .replaceBullet, text: "Fact.")], .missingField("id"))
        expectError([NoteOp(op: .removeBullet)], .missingField("id"))
    }

    func testEmptyAndTooLongTextRejected() {
        expectError([NoteOp(op: .setTitle, text: "   ")], .emptyText)
        expectError(
            [NoteOp(op: .appendBullet, section: "s1", id: "b9", text: "", sources: [2])],
            .emptyText
        )
        let longBullet = String(repeating: "a", count: NotePatchApplier.maxBulletTextLength + 1)
        expectError(
            [NoteOp(op: .appendBullet, section: "s1", id: "b9", text: longBullet, sources: [2])],
            .textTooLong(limit: NotePatchApplier.maxBulletTextLength)
        )
        let longTitle = String(repeating: "a", count: NotePatchApplier.maxTitleLength + 1)
        expectError([NoteOp(op: .setTitle, text: longTitle)], .textTooLong(limit: NotePatchApplier.maxTitleLength))
    }

    func testInvalidIDsRejected() {
        expectError(
            [NoteOp(op: .appendBullet, section: "s1", id: "b 9", text: "Fact.", sources: [2])],
            .invalidID("b 9")
        )
        let longID = String(repeating: "b", count: NotePatchApplier.maxIDLength + 1)
        expectError(
            [NoteOp(op: .appendBullet, section: "s1", id: longID, text: "Fact.", sources: [2])],
            .invalidID(longID)
        )
    }

    func testSourcesMustBeKnownNonEmptyAndUnique() {
        expectError(
            [NoteOp(op: .appendBullet, section: "s1", id: "b9", text: "Fact.", sources: [99])],
            .unknownSource(99)
        )
        expectError(
            [NoteOp(op: .appendBullet, section: "s1", id: "b9", text: "Fact.", sources: [])],
            .emptySources
        )
        expectError(
            [NoteOp(op: .appendBullet, section: "s1", id: "b9", text: "Fact.", sources: [2, 2])],
            .duplicateSource(2)
        )
        expectError(
            [NoteOp(op: .replaceBullet, id: "b1", text: "Fact.", sources: [42])],
            .unknownSource(42)
        )
    }

    func testInvalidCoveredThroughRejected() {
        XCTAssertThrowsError(try apply([], coveredThrough: -2)) { error in
            XCTAssertEqual(error as? NotePatchError, .invalidCoveredThrough(-2))
        }
    }

    func testAllOrNothing() {
        let original = base
        XCTAssertThrowsError(try apply([
            NoteOp(op: .appendBullet, section: "s1", id: "b9", text: "Good.", sources: [2]),
            NoteOp(op: .appendBullet, section: "missing", id: "b10", text: "Bad.", sources: [2]),
        ], to: original))
        XCTAssertEqual(original, base)
    }
}
