import FluidAudio
import Foundation
import IconiqCore

/// Maps lower-level errors onto the frozen `SpeechError` contract.
/// Cancellation is never mapped: callers rethrow it so structured
/// concurrency keeps working.
public enum SpeechErrorMapping {
    public static func map(_ error: Error) -> SpeechError {
        if let speechError = error as? SpeechError { return speechError }
        if let asrError = error as? ASRError {
            switch asrError {
            case .notInitialized:
                return .engineUnavailable
            case .modelLoadFailed, .modelCompilationFailed:
                return .modelMissing
            case .unsupportedPlatform:
                return .engineUnavailable
            case .encoderInstantiationFailed(let message):
                return .modelFailed(message)
            case .processingFailed(let message):
                return .modelFailed(message)
            case .invalidAudioData:
                return .modelFailed("Invalid audio data")
            case .streamingConversionFailed(let underlying):
                return .modelFailed(underlying.localizedDescription)
            case .fileAccessFailed:
                return .modelMissing
            }
        }
        if let diarizerError = error as? Nemotron3Error {
            return .modelFailed(diarizerError.localizedDescription)
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain || nsError.domain.hasSuffix("Speech") {
            return .modelFailed(error.localizedDescription)
        }
        return .modelFailed(error.localizedDescription)
    }

    /// `prepare()` failures surface as `.modelFailed` (except a genuinely
    /// missing download, which stays `.modelMissing`) so the app can mark
    /// the engine failed and keep recording into the safety file. Apple
    /// speech is a manual choice only, never an automatic fallback.
    /// Cancellation is the caller's to rethrow before calling this.
    public static func asPrepareFailure(_ error: Error) -> SpeechError {
        if let speechError = error as? SpeechError {
            switch speechError {
            case .modelMissing, .modelFailed:
                return speechError
            case .microphoneDenied:
                return .modelFailed("Microphone permission denied")
            case .speechPermissionDenied:
                return .modelFailed("Speech permission denied")
            case .engineUnavailable:
                return .modelFailed("Speech engine unavailable on this device")
            case .languageUnsupported:
                return .modelFailed("Speech language is not supported by this engine")
            }
        }
        // Callers check the files first. A model that is there but does not
        // load must not be reported as "not downloaded".
        if case .modelFailed(let message) = map(error) { return .modelFailed(message) }
        return .modelFailed(error.localizedDescription)
    }
}

extension SpeechError {
    /// Short, user-presentable text for a mapped failure.
    public var localizedFailureText: String {
        switch self {
        case .microphoneDenied: return "Microphone permission denied"
        case .speechPermissionDenied: return "Speech permission denied"
        case .engineUnavailable: return "Speech engine unavailable on this device"
        case .languageUnsupported: return "Speech language is not supported by this engine"
        case .modelMissing: return "Speech model is not downloaded"
        case .modelFailed(let message): return message
        }
    }
}
