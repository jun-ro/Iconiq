import Foundation
import IconiqCore
#if canImport(Speech)
import Speech
#endif

/// Simple construction helpers for the app target. Everything that needs a
/// model or a microphone is created lazily by the returned values; nothing
/// here downloads or records.
public enum SpeechFactory {
    /// Makes a speech engine for an engine id. Nemotron is the default on
    /// every device. Apple speech is a manual Settings choice only (it
    /// requires iOS 26 at runtime) and is never selected automatically;
    /// asking for it below iOS 26 falls back to Nemotron.
    public static func makeEngine(_ id: SpeechEngineID) -> any SpeechEngine {
        switch id {
        case .nemotron:
            return NemotronSpeechEngine()
        case .apple:
            if #available(iOS 26, *) {
                #if canImport(Speech)
                return AppleSpeechEngine()
                #endif
            }
            return NemotronSpeechEngine()
        }
    }

    /// Nemotron on every device. Apple speech is never the automatic
    /// default and never an automatic fallback.
    public static func recommendedDefaultID() -> SpeechEngineID {
        .nemotron
    }

    /// Whether the engine can be used on this device right now.
    /// - Apple: iOS 26+, `SpeechTranscriber` available, current locale
    ///   supported (assets themselves are installed separately).
    /// - Nemotron: the verified model is downloaded and has passed its
    ///   on-device self-test (see `NemotronInstaller`).
    public static func isUsable(_ id: SpeechEngineID) async -> Bool {
        switch id {
        case .apple:
            return isAppleSpeechSupportedByDevice()
        case .nemotron:
            return await NemotronInstaller().isInstalled()
        }
    }

    public static func isAppleSpeechSupportedByDevice() -> Bool {
        guard #available(iOS 26, *) else { return false }
        #if canImport(Speech)
        guard SpeechTranscriber.isAvailable else { return false }
        // `supportedLocale(equivalentTo:)` is async; the synchronous
        // `supportedLocales` list covers the same check here.
        let current = Locale.current
        return SpeechTranscriber.supportedLocales.contains { $0.identifier == current.identifier }
            || SpeechTranscriber.supportedLocales.contains { $0.language.languageCode == current.language.languageCode }
        #else
        return false
        #endif
    }

    /// All model installers provided by this module, Nemotron first.
    public static func allInstallers() -> [any ModelInstalling] {
        [
            NemotronInstaller(),
            AppleSpeechInstaller(),
            SpeakerFocusInstaller(),
            VoiceMatchInstaller(),
        ]
    }

    public static func makeMicrophoneCapture(audioFileURL: URL? = nil) -> any AudioCapturing {
        MicrophoneCapture(audioFileURL: audioFileURL)
    }

    public static func makeSpeakerTracker() -> any SpeakerTracking {
        SpeakerTracker()
    }

    public static func makeVoiceEmbedder() -> any VoiceMatching {
        VoiceEmbedder()
    }
}
