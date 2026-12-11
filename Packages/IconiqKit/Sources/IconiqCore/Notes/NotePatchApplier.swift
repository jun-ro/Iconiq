import Foundation

/// Why a patch was rejected. A rejected patch changes nothing.
public enum NotePatchError: Error, Equatable, Sendable {
    case revisionMismatch(expected: Int, got: Int)
    case missingField(String)
    case invalidID(String)
    case duplicateID(String)
    case unknownSection(String)
    case unknownBullet(String)
    case emptyText
    case textTooLong(limit: Int)
    case emptySources
    case unknownSource(Int)
    case duplicateSource(Int)
    case invalidCoveredThrough(Int)
}

/// Applies a model-produced `NotePatch` to `LectureNotes`.
///
/// Pure and all-or-nothing: either every op validates and applies (revision
/// rises by one and `coveredThrough` is set), or the patch is rejected and
/// the input notes are untouched. Ops apply in order, so a bullet may be
/// appended to a section created earlier in the same patch, and a bullet
/// removed earlier in the patch may be re-created with the same id.
///
/// Field rules per op:
/// - `setTitle`: `text` required (the new title, at most 120 characters).
/// - `appendSection`: `id` and `text` (the section title) required.
/// - `appendBullet`: `section`, `id`, `text` and a non-empty `sources`
///   list required. Every source must be in `validSourceIDs`.
/// - `replaceBullet`: `id` and `text` required. `section`, if given, must
///   be the section that contains the bullet. `sources` is optional:
///   `nil` keeps the bullet's existing sources, a present list must be
///   non-empty, and may mix valid new sources with ones the bullet
///   already had.
/// - `removeBullet`: `id` required; `section`, if given, must contain it.
///
/// An empty `ops` list is a valid no-op acknowledgement of the delta: the
/// revision still rises and `coveredThrough` advances.
public enum NotePatchApplier {
    public static let maxTitleLength = 120
    public static let maxSectionTitleLength = 120
    public static let maxBulletTextLength = 1_000
    public static let maxIDLength = 64

    public static func apply(
        _ patch: NotePatch,
        to notes: LectureNotes,
        validSourceIDs: Set<Int>,
        coveredThrough: Int
    ) throws -> LectureNotes {
        guard coveredThrough >= -1 else {
            throw NotePatchError.invalidCoveredThrough(coveredThrough)
        }
        guard patch.baseRevision == notes.revision else {
            throw NotePatchError.revisionMismatch(expected: notes.revision, got: patch.baseRevision)
        }

        var result = notes
        for op in patch.ops {
            try applyOne(op, to: &result, validSourceIDs: validSourceIDs)
        }
        result.revision += 1
        result.coveredThrough = coveredThrough
        return result
    }

    private static func applyOne(_ op: NoteOp, to notes: inout LectureNotes, validSourceIDs: Set<Int>) throws {
        switch op.op {
        case .setTitle:
            notes.title = try checkedText(op.text, field: "text", limit: maxTitleLength)

        case .appendSection:
            let id = try checkedID(op.id, field: "id")
            guard !notes.sections.contains(where: { $0.id == id }) else {
                throw NotePatchError.duplicateID(id)
            }
            let title = try checkedText(op.text, field: "text", limit: maxSectionTitleLength)
            notes.sections.append(NoteSection(id: id, title: title))

        case .appendBullet:
            let sectionID = try checkedID(op.section, field: "section")
            let id = try checkedID(op.id, field: "id")
            guard let sectionIndex = notes.sections.firstIndex(where: { $0.id == sectionID }) else {
                throw NotePatchError.unknownSection(sectionID)
            }
            guard !bulletExists(id, in: notes) else {
                throw NotePatchError.duplicateID(id)
            }
            let text = try checkedText(op.text, field: "text", limit: maxBulletTextLength)
            let sources = try checkedSources(op.sources, validSourceIDs: validSourceIDs)
            notes.sections[sectionIndex].bullets.append(NoteBullet(id: id, text: text, sources: sources))

        case .replaceBullet:
            let id = try checkedID(op.id, field: "id")
            let text = try checkedText(op.text, field: "text", limit: maxBulletTextLength)
            let location = try locateBullet(id, section: op.section, in: notes)
            let sources: [Int]
            if let given = op.sources {
                let existing = notes.sections[location.section].bullets[location.index].sources
                sources = try checkedSources(given, validSourceIDs: validSourceIDs.union(existing))
            } else {
                sources = notes.sections[location.section].bullets[location.index].sources
            }
            notes.sections[location.section].bullets[location.index].text = text
            notes.sections[location.section].bullets[location.index].sources = sources

        case .removeBullet:
            let id = try checkedID(op.id, field: "id")
            let location = try locateBullet(id, section: op.section, in: notes)
            notes.sections[location.section].bullets.remove(at: location.index)
        }
    }

    private static func locateBullet(_ id: String, section: String?, in notes: LectureNotes) throws -> (section: Int, index: Int) {
        if let section {
            guard let sectionIndex = notes.sections.firstIndex(where: { $0.id == section }) else {
                throw NotePatchError.unknownSection(section)
            }
            guard let bulletIndex = notes.sections[sectionIndex].bullets.firstIndex(where: { $0.id == id }) else {
                throw NotePatchError.unknownBullet(id)
            }
            return (sectionIndex, bulletIndex)
        }
        for (sectionIndex, sectionValue) in notes.sections.enumerated() {
            if let bulletIndex = sectionValue.bullets.firstIndex(where: { $0.id == id }) {
                return (sectionIndex, bulletIndex)
            }
        }
        throw NotePatchError.unknownBullet(id)
    }

    private static func bulletExists(_ id: String, in notes: LectureNotes) -> Bool {
        notes.sections.contains { $0.bullets.contains { $0.id == id } }
    }

    private static func checkedID(_ value: String?, field: String) throws -> String {
        guard let value, !value.isEmpty else {
            throw NotePatchError.missingField(field)
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == value, trimmed.count <= maxIDLength,
              trimmed.unicodeScalars.allSatisfy({
                  !CharacterSet.whitespacesAndNewlines.contains($0)
                      && !CharacterSet.controlCharacters.contains($0)
              })
        else {
            throw NotePatchError.invalidID(value)
        }
        return trimmed
    }

    private static func checkedText(_ value: String?, field: String, limit: Int) throws -> String {
        guard let value else {
            throw NotePatchError.missingField(field)
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NotePatchError.emptyText
        }
        guard trimmed.count <= limit else {
            throw NotePatchError.textTooLong(limit: limit)
        }
        return trimmed
    }

    private static func checkedSources(_ value: [Int]?, validSourceIDs: Set<Int>) throws -> [Int] {
        guard let value else {
            throw NotePatchError.missingField("sources")
        }
        guard !value.isEmpty else {
            throw NotePatchError.emptySources
        }
        var seen = Set<Int>()
        for source in value {
            guard seen.insert(source).inserted else {
                throw NotePatchError.duplicateSource(source)
            }
            guard validSourceIDs.contains(source) else {
                throw NotePatchError.unknownSource(source)
            }
        }
        return value
    }
}
