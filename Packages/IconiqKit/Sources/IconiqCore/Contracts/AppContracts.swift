import Foundation
import Observation

public enum RecordingStatus: Equatable, Sendable {
    case preparing
    case recording
    case paused
    /// A call or another app took the microphone.
    case interrupted
    case finishing
    case failed(String)
}

public enum SpeakerFocusStatus: Equatable, Sendable {
    case off
    case listening
    case active
    /// Stopped to save heat or battery. Transcription continues.
    case suspended
    case failed
}

public struct VoiceSuggestion: Equatable, Sendable {
    public var slot: Int
    public var voice: VoiceProfile

    public init(slot: Int, voice: VoiceProfile) {
        self.slot = slot
        self.voice = voice
    }
}

/// Implementations must be `@Observable` so SwiftUI tracks them through this protocol.
@MainActor
public protocol LiveSessionControlling: AnyObject, Observable {
    var meta: SessionMeta { get }
    var status: RecordingStatus { get }
    var elapsed: TimeInterval { get }
    /// 0...1
    var level: Float { get }
    /// Slot speaking now, if known.
    var activeSlot: Int? { get }
    var segments: [TranscriptSegment] { get }
    /// Hidden word indices per segment id. Empty when cleanup is off.
    var hiddenWords: [Int: Set<Int>] { get }
    var partialText: String { get }
    var notes: LectureNotes { get }
    var notesStatus: NotesStatus { get }
    var speakerFocus: SpeakerFocusStatus { get }
    var suggestion: VoiceSuggestion? { get }

    func pause()
    func resume()
    func focus(on slot: Int?)
    func rename(slot: Int, to name: String)
    func answerSuggestion(accept: Bool)
    /// Saves this speaker's voice for later sessions.
    func rememberVoice(slot: Int) async throws
    func finish() async
    func discard() async
}

/// One finished session.
@MainActor
public protocol SessionDetailControlling: AnyObject, Observable {
    var meta: SessionMeta { get }
    var segments: [TranscriptSegment] { get }
    var hiddenWords: [Int: Set<Int>] { get }
    var notes: LectureNotes? { get }
    var notesStatus: NotesStatus { get }
    var media: MediaStage? { get }
    var mediaDirectory: URL? { get }
    var isSynced: Bool { get }

    func load() async
    func rename(to title: String) async
    func focus(on slot: Int?) async
    func retryNotes() async
    func makeMedia() async
}

/// Root object handed to the interface.
@MainActor
public protocol AppControlling: AnyObject, Observable {
    var sessions: [SessionMeta] { get }
    var isLoading: Bool { get }
    var loadError: String? { get }
    var live: (any LiveSessionControlling)? { get }
    var syncedSessions: Set<UUID> { get }

    var preferredEngine: SpeechEngineID { get set }
    var speakerFocusEnabled: Bool { get set }
    var cleanupEnabled: Bool { get set }
    var keepAudio: Bool { get set }
    var autoMakeMedia: Bool { get set }

    var models: any ModelManaging { get }
    var provider: any ProviderConfiguring { get }
    var llm: any LLMCompleting { get }
    var sync: any SyncManaging { get }

    func refresh() async
    func startSession() async throws
    func detail(for id: UUID) -> any SessionDetailControlling
    func delete(_ id: UUID) async
}
