import Foundation

/// Extra per-session bookkeeping that must survive an app kill: where the
/// live transcript stopped, which time ranges still need filling from the
/// safety audio, and whether the user renamed the session. Stored as
/// `recovery.json` in the session folder, written atomically.
public struct SessionRecovery: Codable, Equatable, Sendable {
    /// A stretch of session time with no settled words yet.
    public struct Gap: Codable, Equatable, Sendable {
        /// Session time the missing text starts at.
        public var start: TimeInterval
        /// Session time it ends at. Nil while recording is still open-ended.
        public var end: TimeInterval?
        public var filled: Bool

        public init(start: TimeInterval, end: TimeInterval? = nil, filled: Bool = false) {
            self.start = start
            self.end = end
            self.filled = filled
        }
    }

    public var gaps: [Gap]
    /// True once nothing more can be added to the transcript: every gap is
    /// filled, or the audio for it is gone or unreadable. False while
    /// recording, so a crash always leads to a check of the safety audio.
    public var transcriptComplete: Bool
    /// End of the last settled word received live.
    public var lastSettledEnd: TimeInterval
    /// Session duration at the last save.
    public var duration: TimeInterval
    /// The user took title control; notes titles must not overwrite it.
    public var userRenamedTitle: Bool
    /// The final notes pass succeeded for the current transcript.
    public var notesFinalized: Bool
    /// Times the safety audio could not be transcribed for a reason other
    /// than a missing model.
    public var fillFailures: Int

    public init(
        gaps: [Gap] = [],
        transcriptComplete: Bool = false,
        lastSettledEnd: TimeInterval = 0,
        duration: TimeInterval = 0,
        userRenamedTitle: Bool = false,
        notesFinalized: Bool = false,
        fillFailures: Int = 0
    ) {
        self.gaps = gaps
        self.transcriptComplete = transcriptComplete
        self.lastSettledEnd = lastSettledEnd
        self.duration = duration
        self.userRenamedTitle = userRenamedTitle
        self.notesFinalized = notesFinalized
        self.fillFailures = fillFailures
    }

    public var openGapStart: TimeInterval? {
        gaps.first(where: { !$0.filled && $0.end == nil })?.start
    }
}

/// Reads and writes `recovery.json` inside a session folder.
public enum SessionRecoveryStore {
    public static let fileName = "recovery.json"

    public static func url(in directory: URL) -> URL {
        directory.appendingPathComponent(fileName)
    }

    public static func load(from directory: URL) -> SessionRecovery {
        let url = url(in: directory)
        guard let data = try? Data(contentsOf: url),
              let recovery = try? JSONDecoder().decode(SessionRecovery.self, from: data) else {
            return SessionRecovery()
        }
        return recovery
    }

    public static func save(_ recovery: SessionRecovery, in directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(recovery).write(
            to: url(in: directory),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }
}
