import Foundation
import IconiqCleanup
import IconiqCloud
import IconiqCore
import IconiqMedia
import IconiqSpeech
import IconiqSync

/// Builds the real app: every module meets the others only here.
@MainActor
enum AppModel {
    static func makeController() -> AppController {
        let defaults = UserDefaults.standard
        let secrets = KeychainStore()
        let store = FileSessionStore(root: FileSessionStore.defaultRoot)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

        let savedProvider = ProviderStore(defaults: defaults, secrets: secrets)
        let llm = LLMClient(provider: savedProvider, secrets: secrets, version: version)
        let notes = NotesEngine(llm: llm, provider: savedProvider)

        let deps = AppDependencies(
            store: store,
            models: ModelManager(installers: SpeechFactory.allInstallers() + [CleanupInstaller()]),
            provider: ObservedProvider(base: savedProvider) { await notes.providerChanged() },
            llm: llm,
            notes: notes,
            sync: SyncManager(sessionStore: store, secrets: secrets, defaults: defaults),
            media: BackgroundMedia(pipeline: MediaPipeline(store: store, llm: llm)),
            makeCapture: { SpeechFactory.makeMicrophoneCapture(audioFileURL: $0) },
            makeEngine: { SpeechFactory.makeEngine($0) },
            makeSpeakerTracker: { SpeechFactory.makeSpeakerTracker() },
            voiceMatching: SpeechFactory.makeVoiceEmbedder(),
            cleaner: CleanupTagger(),
            transcribeFile: transcribe,
            thermalStates: thermalStates,
            clock: SystemClock(),
            defaults: defaults
        )
        return AppController(deps: deps)
    }

    /// Reads part of a saved recording again, for words the live engine missed.
    @Sendable
    private nonisolated static func transcribe(
        url: URL, start: TimeInterval, end: TimeInterval?, engine: SpeechEngineID
    ) -> AsyncThrowingStream<SpeechEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let transcriber = FileTranscriber(engine: SpeechFactory.makeEngine(engine))
                    let words = try await transcriber.transcribe(fileURL: url, startTime: start, endTime: end)
                    continuation.yield(.words(words))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// A steady reading every 12 seconds: the recorder waits for two cooler
    /// readings before it starts speaker tracking again.
    @Sendable
    private nonisolated static func thermalStates() -> AsyncStream<ProcessInfo.ThermalState> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                while !Task.isCancelled {
                    continuation.yield(ProcessInfo.processInfo.thermalState)
                    try? await Task.sleep(for: .seconds(12))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Tells the notes writer about a new key or provider, so waiting notes
/// continue at once.
private struct ObservedProvider: ProviderConfiguring {
    let base: ProviderStore
    let onChange: @Sendable () async -> Void

    func settings() async -> ProviderSettings? { await base.settings() }
    func hasKey() async -> Bool { await base.hasKey() }

    func save(_ settings: ProviderSettings, key: String?) async throws {
        try await base.save(settings, key: key)
        await onChange()
    }

    func removeKey() async throws {
        try await base.removeKey()
        await onChange()
    }
}
