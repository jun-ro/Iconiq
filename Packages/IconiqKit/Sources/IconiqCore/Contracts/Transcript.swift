import Foundation

/// 16 kHz mono audio in -1...1. `startSample` counts from the start of the session, excluding pauses.
public struct AudioChunk: Sendable {
    public static let sampleRate = 16_000
    public var samples: [Float]
    public var startSample: Int64

    public init(samples: [Float], startSample: Int64) {
        self.samples = samples
        self.startSample = startSample
    }

    public var startTime: TimeInterval { Double(startSample) / Double(Self.sampleRate) }
    public var duration: TimeInterval { Double(samples.count) / Double(Self.sampleRate) }
}

public enum SpeakerLabel: Codable, Hashable, Sendable {
    /// Speaker frames for this word have not arrived yet.
    case pending
    /// No speaker was active enough to decide.
    case unknown
    /// Two or more people spoke at once.
    case overlap
    /// Diarizer slot, 0...7, in order of first appearance.
    case slot(Int)
}

public struct TranscriptWord: Codable, Hashable, Sendable {
    public var text: String
    public var start: TimeInterval
    public var end: TimeInterval
    public var speaker: SpeakerLabel

    public init(text: String, start: TimeInterval, end: TimeInterval, speaker: SpeakerLabel = .pending) {
        self.text = text
        self.start = start
        self.end = end
        self.speaker = speaker
    }
}

/// A run of settled words. Ids increase by one within a session and are cited by notes and scenes.
public struct TranscriptSegment: Codable, Hashable, Identifiable, Sendable {
    public var id: Int
    public var words: [TranscriptWord]

    public init(id: Int, words: [TranscriptWord]) {
        self.id = id
        self.words = words
    }

    public var start: TimeInterval { words.first?.start ?? 0 }
    public var end: TimeInterval { words.last?.end ?? 0 }
    public var text: String { words.map(\.text).joined(separator: " ") }

    /// Text of one speaker. `nil` means everyone.
    public func text(focusedOn slot: Int?) -> String {
        guard let slot else { return text }
        return words.filter { $0.speaker == .slot(slot) }.map(\.text).joined(separator: " ")
    }
}

/// Speaker activity, 10 ms per frame, `frames * slotCount` values, row per frame.
public struct SpeakerFrames: Sendable {
    public static let frameDuration: TimeInterval = 0.01
    public var firstFrame: Int
    public var slotCount: Int
    public var probabilities: [Float]

    public init(firstFrame: Int, slotCount: Int, probabilities: [Float]) {
        self.firstFrame = firstFrame
        self.slotCount = slotCount
        self.probabilities = probabilities
    }

    public var frameCount: Int { slotCount == 0 ? 0 : probabilities.count / slotCount }
}

/// A speaker heard in one session.
public struct SessionSpeaker: Codable, Hashable, Identifiable, Sendable {
    public var slot: Int
    public var name: String?
    /// Set when the user accepted a match with a saved voice.
    public var voiceID: UUID?
    public var heardSeconds: TimeInterval
    public var id: Int { slot }

    public init(slot: Int, name: String? = nil, voiceID: UUID? = nil, heardSeconds: TimeInterval = 0) {
        self.slot = slot
        self.name = name
        self.voiceID = voiceID
        self.heardSeconds = heardSeconds
    }

    public var displayName: String { name ?? "Speaker \(slot + 1)" }
}

/// A saved voice. Holds an embedding only, never audio.
public struct VoiceProfile: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var embedding: [Float]
    public var createdAt: Date

    public init(id: UUID = UUID(), name: String, embedding: [Float], createdAt: Date = .now) {
        self.id = id
        self.name = name
        self.embedding = embedding
        self.createdAt = createdAt
    }
}
