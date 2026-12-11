import Foundation

public struct NoteBullet: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var text: String
    /// Transcript segments that support this bullet.
    public var sources: [Int]

    public init(id: String, text: String, sources: [Int] = []) {
        self.id = id
        self.text = text
        self.sources = sources
    }
}

public struct NoteSection: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var bullets: [NoteBullet]

    public init(id: String, title: String, bullets: [NoteBullet] = []) {
        self.id = id
        self.title = title
        self.bullets = bullets
    }
}

public struct LectureNotes: Codable, Hashable, Sendable {
    public var title: String
    public var revision: Int
    public var sections: [NoteSection]
    /// Last transcript segment the notes include. -1 means none.
    public var coveredThrough: Int

    public init(title: String = "", revision: Int = 0, sections: [NoteSection] = [], coveredThrough: Int = -1) {
        self.title = title
        self.revision = revision
        self.sections = sections
        self.coveredThrough = coveredThrough
    }
}

/// Wire format: `{"op":"appendBullet","section":"s1","id":"b4","text":"...","sources":[12]}`.
/// Flat on purpose, because language models handle it better than nested enums.
public struct NoteOp: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case setTitle, appendSection, appendBullet, replaceBullet, removeBullet
    }

    public var op: Kind
    public var section: String?
    public var id: String?
    public var text: String?
    public var sources: [Int]?

    public init(op: Kind, section: String? = nil, id: String? = nil, text: String? = nil, sources: [Int]? = nil) {
        self.op = op
        self.section = section
        self.id = id
        self.text = text
        self.sources = sources
    }
}

public struct NotePatch: Codable, Hashable, Sendable {
    public var baseRevision: Int
    public var ops: [NoteOp]

    public init(baseRevision: Int, ops: [NoteOp]) {
        self.baseRevision = baseRevision
        self.ops = ops
    }
}

public enum NotesStatus: Equatable, Sendable {
    /// No API key. Transcription still works.
    case off
    case idle
    case updating
    case waitingForNetwork
    case retrying(at: Date)
    case failed(LLMError)
}

public enum NotesEvent: Sendable {
    case notes(LectureNotes)
    case status(NotesStatus)
}

public protocol NotesWriting: Sendable {
    func start(session: UUID, notes: LectureNotes?) async -> AsyncStream<NotesEvent>
    func add(_ segments: [TranscriptSegment], focusedSlot: Int?) async
    /// Reads the full transcript. Throws if it cannot finish, so the caller can retry later.
    func finalize(session: UUID, transcript: [TranscriptSegment], focusedSlot: Int?) async throws -> LectureNotes
}
