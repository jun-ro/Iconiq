import Foundation

public enum SessionPhase: String, Codable, Sendable {
    case recording
    /// Recording ended. The final notes pass has not succeeded yet.
    case needsNotes
    /// Notes are done. Teaching media is not.
    case needsMedia
    case ready
}

public struct SessionMeta: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var createdAt: Date
    public var duration: TimeInterval
    public var phase: SessionPhase
    public var engine: SpeechEngineID
    public var speakers: [SessionSpeaker]
    /// Speaker the user follows. `nil` means everyone.
    public var focusedSlot: Int?

    public init(
        id: UUID = UUID(), title: String, createdAt: Date = .now, duration: TimeInterval = 0,
        phase: SessionPhase = .recording, engine: SpeechEngineID,
        speakers: [SessionSpeaker] = [], focusedSlot: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.duration = duration
        self.phase = phase
        self.engine = engine
        self.speakers = speakers
        self.focusedSlot = focusedSlot
    }
}

/// File storage. Writes are atomic, transcript writes append.
public protocol SessionStoring: Sendable {
    func list() async throws -> [SessionMeta]
    func load(_ id: UUID) async throws -> SessionMeta
    func save(_ meta: SessionMeta) async throws
    func delete(_ id: UUID) async throws

    /// A segment with an existing id replaces the earlier one when read back.
    func append(_ segments: [TranscriptSegment], to id: UUID) async throws
    func transcript(_ id: UUID) async throws -> [TranscriptSegment]

    func notes(_ id: UUID) async throws -> LectureNotes?
    func save(_ notes: LectureNotes, for id: UUID) async throws

    func plan(_ id: UUID) async throws -> ScenePlan?
    func save(_ plan: ScenePlan, for id: UUID) async throws

    /// Created if missing.
    func mediaDirectory(_ id: UUID) async throws -> URL

    func voices() async throws -> [VoiceProfile]
    func save(_ voices: [VoiceProfile]) async throws
}
