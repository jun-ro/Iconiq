import Foundation

public enum SpeechEngineID: String, Codable, CaseIterable, Sendable {
    case apple
    case nemotron
}

public enum SpeechEvent: Sendable {
    /// Unsettled tail. Replaces the previous partial.
    case partial(String)
    /// Settled words with absolute session times. Never sent twice.
    case words([TranscriptWord])
}

public enum SpeechError: Error, Equatable, Sendable {
    case microphoneDenied
    case speechPermissionDenied
    case engineUnavailable
    case languageUnsupported
    case modelMissing
    case modelFailed(String)
}

/// Usage: `prepare`, `start`, many `feed`, then `finish`.
public protocol SpeechEngine: Sendable {
    var id: SpeechEngineID { get }
    func prepare() async throws
    /// The stream ends after `finish`, or throws if the engine cannot continue.
    func start(locale: Locale) async throws -> AsyncThrowingStream<SpeechEvent, Error>
    func feed(_ chunk: AudioChunk) async throws
    /// Emits all remaining words before returning.
    func finish() async throws
}

/// Optional. Recording must continue if this fails.
public protocol SpeakerTracking: Sendable {
    func prepare() async throws
    func start() async throws -> AsyncThrowingStream<SpeakerFrames, Error>
    func feed(_ chunk: AudioChunk) async throws
    func finish() async throws
}

public protocol VoiceMatching: Sendable {
    func prepare() async throws
    /// Needs at least 3 seconds of one person's speech.
    func embedding(for samples: [Float]) async throws -> [Float]
}

public enum CaptureEvent: Sendable {
    case audio(AudioChunk)
    /// 0...1, about 20 times per second.
    case level(Float)
    case interrupted
    case resumed
    case routeChanged(String)
}

public protocol AudioCapturing: Sendable {
    func start() async throws -> AsyncThrowingStream<CaptureEvent, Error>
    func pause() async
    func resume() async throws
    func stop() async
}

public enum ModelID: String, Codable, CaseIterable, Sendable {
    case appleSpeech
    case nemotronSpeech
    case speakerFocus
    case voiceMatch
    case speechCleanup
}

public enum ModelState: Equatable, Sendable {
    case unavailable(reason: String)
    case notInstalled(approximateBytes: Int64?)
    case downloading(fraction: Double)
    case installed
    case failed(String)
}

public protocol ModelManaging: Sendable {
    func state(of model: ModelID) async -> ModelState
    /// Emits the current state first, then every change.
    func updates(for model: ModelID) async -> AsyncStream<ModelState>
    func install(_ model: ModelID, allowCellular: Bool) async
    func cancel(_ model: ModelID) async
    func remove(_ model: ModelID) async throws
}
