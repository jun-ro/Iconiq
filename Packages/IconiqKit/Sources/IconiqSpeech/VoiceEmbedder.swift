import FluidAudio
import Foundation
import IconiqCore

public enum VoiceEmbedderError: Error, Equatable, Sendable {
    case tooShort(seconds: TimeInterval)
    case notPrepared

    public var message: String {
        switch self {
        case .tooShort:
            return "Voice embedding needs at least 3 seconds of speech"
        case .notPrepared:
            return "Voice embedder is not prepared"
        }
    }
}

/// CAM++ voice embeddings (192 values, L2-normalised) behind
/// `VoiceMatching`. At least 3 seconds of 16 kHz mono audio is required.
///
/// `prepare()` failures surface as `SpeechError.modelFailed` (a missing
/// download stays `.modelMissing`) so the app can fall back without
/// losing audio. Call `release()` when done embedding so the model is
/// not retained.
public actor VoiceEmbedder: VoiceMatching {
    public static let minimumSeconds: TimeInterval = 3
    public static let minimumSamples = Int(minimumSeconds) * AudioChunk.sampleRate

    private let modelsBaseDirectory: URL
    private let makeEmbedder: @Sendable () async throws -> CampPlusEmbedder
    private let requiresInstalledFiles: Bool
    private var embedder: CampPlusEmbedder?
    private var prepared = false

    public init(modelsBaseDirectory: URL = ModelsDirectory.default) {
        self.modelsBaseDirectory = modelsBaseDirectory
        self.makeEmbedder = {
            let root = VoiceMatchInstaller.rootDirectory(modelsBase: modelsBaseDirectory)
            return CampPlusEmbedder(models: try CampPlusModels.load(from: root))
        }
        self.requiresInstalledFiles = true
    }

    /// Test seam.
    init(makeEmbedder: @escaping @Sendable () async throws -> CampPlusEmbedder, modelsBaseDirectory: URL = ModelsDirectory.default) {
        self.modelsBaseDirectory = modelsBaseDirectory
        self.makeEmbedder = makeEmbedder
        self.requiresInstalledFiles = false
    }

    public func prepare() async throws {
        if prepared { return }
        let installer = VoiceMatchInstaller(modelsBaseDirectory: modelsBaseDirectory)
        if requiresInstalledFiles {
            guard installer.hasVerifiedFiles() else { throw SpeechError.modelMissing }
        }
        do {
            let loaded = try await makeEmbedder()
            self.embedder = loaded
            if requiresInstalledFiles, !(await installer.isInstalled()) {
                // One silent embed is the device pass (see installer).
                _ = try await loaded.embed(audio: [Float](repeating: 0, count: Self.minimumSamples))
                installer.recordSelfTestPass()
            }
        } catch is CancellationError {
            embedder = nil
            throw CancellationError()
        } catch {
            embedder = nil
            throw SpeechErrorMapping.asPrepareFailure(error)
        }
        prepared = true
    }

    public func embedding(for samples: [Float]) async throws -> [Float] {
        guard samples.count >= Self.minimumSamples else {
            throw VoiceEmbedderError.tooShort(seconds: Double(samples.count) / Double(AudioChunk.sampleRate))
        }
        if !prepared { try await prepare() }
        guard let embedder else { throw VoiceEmbedderError.notPrepared }
        let clamped = samples.map { min(1, max(-1, $0)) }
        do {
            let result = try await embedder.embed(audio: clamped)
            guard result.count == CampPlusEmbedder.embeddingDim else {
                throw SpeechError.modelFailed("Voice model returned an unexpected embedding")
            }
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as SpeechError {
            throw error
        } catch {
            throw SpeechErrorMapping.map(error)
        }
    }

    /// Releases the loaded model. The next `prepare()`/`embedding()` reloads it.
    public func release() async {
        embedder = nil
        prepared = false
    }
}
