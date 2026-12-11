import Foundation

/// Errors raised by the coordinator itself. Speech and model failures keep
/// their own contract error types.
public enum CoordinatorError: Error, Equatable, Sendable {
    /// A live session already exists; only one may run at a time.
    case sessionAlreadyLive
    /// `rememberVoice` needs at least 3 seconds of one speaker's clean speech.
    case notEnoughCleanSpeech
}

/// UserDefaults keys shared by `AppController`, `LiveSession` and
/// `SessionFinisher`, so there is exactly one place each setting lives.
public enum CoordinatorSettingsKey {
    public static let preferredEngine = "iconiq.preferredEngine"
    public static let speakerFocusEnabled = "iconiq.speakerFocusEnabled"
    public static let cleanupEnabled = "iconiq.cleanupEnabled"
    public static let keepAudio = "iconiq.keepAudio"
    public static let autoMakeMedia = "iconiq.autoMakeMedia"
}

/// A clock the coordinator can wait on. Tests supply a controllable clock so
/// no test ever sleeps for real.
public protocol SessionClock: Sendable {
    func now() -> Date
    /// Waits the interval, honouring cancellation.
    func sleep(_ interval: TimeInterval) async throws
}

public struct SystemClock: SessionClock {
    public init() {}
    public func now() -> Date { Date.now }
    public func sleep(_ interval: TimeInterval) async throws {
        guard interval > 0 else { return }
        try await Task.sleep(for: .seconds(interval))
    }
}

/// Everything the coordinator needs from outside Core, as protocol values or
/// factory closures. The app target builds one of these and hands it to
/// `AppController`; feature modules never meet each other.
///
/// - `makeCapture(safetyAudioURL)` creates the microphone capture writing
///   its temporary safety audio to that URL.
/// - `makeEngine(id)` creates a speech engine for the chosen engine.
/// - `makeSpeakerTracker()` creates the optional diarizer, or returns nil
///   when speaker focus is unavailable on this device.
/// - `voiceMatching` is optional: without it there are no voice suggestions
///   and `rememberVoice` throws.
/// - `cleaner` is optional: without it `hiddenWords` stays empty.
/// - `transcribeFile` transcribes the safety audio from `startTime` to
///   `endTime` (nil means the end of the file) with the given engine,
///   emitting words at absolute session times.
/// - `thermalStates` streams `ProcessInfo.ThermalState` readings on a steady
///   interval, not only on change: resuming needs two cooler readings.
public struct AppDependencies: Sendable {
    public var store: any SessionStoring
    public var models: any ModelManaging
    public var provider: any ProviderConfiguring
    public var llm: any LLMCompleting
    public var notes: any NotesWriting
    public var sync: any SyncManaging
    public var media: any MediaProducing

    public var makeCapture: @Sendable (URL) -> any AudioCapturing
    public var makeEngine: @Sendable (SpeechEngineID) -> any SpeechEngine
    public var makeSpeakerTracker: @Sendable () -> (any SpeakerTracking)?

    public var voiceMatching: (any VoiceMatching)?
    public var cleaner: (any SpeechCleaning)?

    public var transcribeFile: @Sendable (_ url: URL, _ startTime: TimeInterval, _ endTime: TimeInterval?, _ engine: SpeechEngineID) -> AsyncThrowingStream<SpeechEvent, Error>
    public var thermalStates: @Sendable () -> AsyncStream<ProcessInfo.ThermalState>

    public var clock: any SessionClock
    public var defaults: UserDefaults

    /// Root of the per-session folders. Defaults to the file store's root
    /// when the store is a `FileSessionStore`, else the standard location.
    public var sessionsRoot: URL

    public init(
        store: any SessionStoring,
        models: any ModelManaging,
        provider: any ProviderConfiguring,
        llm: any LLMCompleting,
        notes: any NotesWriting,
        sync: any SyncManaging,
        media: any MediaProducing,
        makeCapture: @escaping @Sendable (URL) -> any AudioCapturing,
        makeEngine: @escaping @Sendable (SpeechEngineID) -> any SpeechEngine,
        makeSpeakerTracker: @escaping @Sendable () -> (any SpeakerTracking)?,
        voiceMatching: (any VoiceMatching)? = nil,
        cleaner: (any SpeechCleaning)? = nil,
        transcribeFile: @escaping @Sendable (URL, TimeInterval, TimeInterval?, SpeechEngineID) -> AsyncThrowingStream<SpeechEvent, Error>,
        thermalStates: @escaping @Sendable () -> AsyncStream<ProcessInfo.ThermalState>,
        clock: any SessionClock,
        defaults: UserDefaults,
        sessionsRoot: URL? = nil
    ) {
        self.store = store
        self.models = models
        self.provider = provider
        self.llm = llm
        self.notes = notes
        self.sync = sync
        self.media = media
        self.makeCapture = makeCapture
        self.makeEngine = makeEngine
        self.makeSpeakerTracker = makeSpeakerTracker
        self.voiceMatching = voiceMatching
        self.cleaner = cleaner
        self.transcribeFile = transcribeFile
        self.thermalStates = thermalStates
        self.clock = clock
        self.defaults = defaults
        if let sessionsRoot {
            self.sessionsRoot = sessionsRoot
        } else if let fileStore = store as? FileSessionStore {
            self.sessionsRoot = fileStore.root
        } else {
            self.sessionsRoot = FileSessionStore.defaultRoot
        }
    }

    /// Folder holding one session's files, including `safety.caf` and
    /// `recovery.json`.
    public func sessionDirectory(_ id: UUID) -> URL {
        sessionsRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// The temporary safety audio written during recording. Deleted once the
    /// transcript is complete unless the user keeps audio.
    public func safetyAudioURL(_ id: UUID) -> URL {
        sessionDirectory(id).appendingPathComponent("safety.caf")
    }

    public var keepAudio: Bool { defaults.bool(forKey: CoordinatorSettingsKey.keepAudio) }
    public var autoMakeMedia: Bool {
        // Default on when never set: the job starts by itself after Finish.
        defaults.object(forKey: CoordinatorSettingsKey.autoMakeMedia) == nil
            ? true
            : defaults.bool(forKey: CoordinatorSettingsKey.autoMakeMedia)
    }
    public var speakerFocusEnabledSetting: Bool {
        defaults.object(forKey: CoordinatorSettingsKey.speakerFocusEnabled) == nil
            ? true
            : defaults.bool(forKey: CoordinatorSettingsKey.speakerFocusEnabled)
    }
    public var cleanupEnabledSetting: Bool {
        defaults.object(forKey: CoordinatorSettingsKey.cleanupEnabled) == nil
            ? true
            : defaults.bool(forKey: CoordinatorSettingsKey.cleanupEnabled)
    }
}
