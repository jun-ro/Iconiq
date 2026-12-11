import FluidAudio
import Foundation
import IconiqCore
import Network
#if canImport(Speech)
import Speech
#endif

// MARK: - Shared FluidAudio installer

enum FluidFilePlan {
    case tree(prefix: String, map: @Sendable (String) -> String?)
    case files([String])
}

struct FluidModelSpec {
    var model: ModelID
    var root: URL
    /// Paths, relative to `root`, that must exist for "installed".
    var requiredPaths: [String]
    var approximateBytes: Int64?
    var plans: [FluidFilePlan]
    /// Relative paths removed by `remove()`. Empty means the whole root.
    var removePaths: [String] = []
    /// Optional marker file (name relative to root, exact contents) that
    /// FluidAudio checks before trusting a cache.
    var markerName: String?
    var markerContents: String?
    /// Identity of the model build. It keys the remembered self-test pass, so
    /// a passed test is not repeated at every launch but is re-run after a
    /// model change. An iOS update does not reset it: that would make a
    /// downloaded model look missing.
    var version: String
    /// Short message used when the on-device load/self-test fails.
    var failureMessage: String
    /// Loads the model once and runs one short silent inference. The
    /// loaded model is released when this returns; nothing is retained.
    var selfTest: @Sendable () async throws -> Void
}

final class FluidAudioModelInstaller: ModelInstalling, @unchecked Sendable {
    let spec: FluidModelSpec
    private let downloader: any ModelDownloading
    private let defaults: UserDefaults

    init(spec: FluidModelSpec, downloader: any ModelDownloading = HuggingFaceDownloader(), defaults: UserDefaults = .standard) {
        self.spec = spec
        self.downloader = downloader
        self.defaults = defaults
    }

    var model: ModelID { spec.model }
    var approximateBytes: Int64? { spec.approximateBytes }

    func unavailableReason() async -> String? { nil }

    /// Files on disk verify (ignores the remembered self-test pass).
    func hasVerifiedFiles() -> Bool {
        guard FileManager.default.fileExists(atPath: completionMarker.path),
              ModelFileVerifier.isInstalled(at: spec.root, requiredPaths: spec.requiredPaths)
        else { return false }
        if let markerName = spec.markerName, let expected = spec.markerContents {
            let url = spec.root.appendingPathComponent(markerName)
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  text.trimmingCharacters(in: .whitespacesAndNewlines) == expected.trimmingCharacters(in: .whitespacesAndNewlines)
            else { return false }
        }
        return true
    }

    /// Written after the last file. The required paths alone cannot show that
    /// every file inside a model bundle arrived.
    private var completionMarker: URL {
        spec.root.appendingPathComponent(".iconiq-complete-\(spec.version)")
    }

    /// Remembered pass for this exact model version.
    var selfTestPassKey: String { spec.version }

    var hasPassedSelfTest: Bool {
        defaults.string(forKey: storageKey) == selfTestPassKey
    }

    /// Records a pass earned by a successful engine `prepare()` load test.
    func recordSelfTestPass() {
        defaults.set(selfTestPassKey, forKey: storageKey)
    }

    private var storageKey: String { "iconiq.modelSelfTest.\(spec.model.rawValue)" }

    /// "Installed" means the verified files are present **and** the model
    /// passed its load-and-silent-inference test on this device/OS.
    func isInstalled() async -> Bool {
        hasVerifiedFiles() && hasPassedSelfTest
    }

    func install(allowCellular: Bool, progress: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        if let reason = await unavailableReason() {
            throw SpeechError.modelFailed(reason)
        }
        if await isInstalled() {
            progress(1)
            return
        }
        var files: [RemoteModelFile] = []
        var seenLocal: Set<String> = []
        for plan in spec.plans {
            try Task.checkCancellation()
            switch plan {
            case .tree(let prefix, let map):
                let listed = try await downloader.listFiles(repo: Self.repo(for: spec), prefix: prefix, allowCellular: allowCellular)
                for file in listed {
                    guard let local = map(file.remotePath), seenLocal.insert(local).inserted else { continue }
                    files.append(RemoteModelFile(repo: file.repo, remotePath: file.remotePath, localPath: local, size: file.size))
                }
            case .files(let names):
                for name in names where seenLocal.insert(name).inserted {
                    files.append(RemoteModelFile(repo: Self.repo(for: spec), remotePath: name, localPath: name, size: -1))
                }
            }
        }
        guard !files.isEmpty else { throw SpeechError.modelFailed("No model files found to download") }

        try await downloader.download(files: files, into: spec.root, allowCellular: allowCellular, progress: progress)
        try Task.checkCancellation()

        if let markerName = spec.markerName, let contents = spec.markerContents {
            try FileManager.default.createDirectory(at: spec.root, withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: spec.root.appendingPathComponent(markerName), options: .atomic)
        }
        try FileManager.default.createDirectory(at: spec.root, withIntermediateDirectories: true)
        try Data().write(to: completionMarker, options: .atomic)

        guard hasVerifiedFiles() else {
            throw SpeechError.modelFailed("Downloaded model failed verification and was not installed")
        }

        // Load-once self-test (reference device is an iPhone 14 Pro / A16,
        // where some FluidAudio int8 encoders cannot load at all). The
        // loaded model is released inside the test; nothing is retained.
        // A pass is remembered per model version so launches do not repeat
        // it. On failure the files are removed and a short error is thrown.
        if !hasPassedSelfTest {
            do {
                try await spec.selfTest()
            } catch is CancellationError {
                // Keep the download; the next install only repeats the test.
                throw CancellationError()
            } catch {
                defaults.removeObject(forKey: storageKey)
                try? await remove()
                throw SpeechError.modelFailed(spec.failureMessage)
            }
            defaults.set(selfTestPassKey, forKey: storageKey)
        }
        ModelFileVerifier.excludeFromBackup(spec.root)
        progress(1)
    }

    func remove() async throws {
        defaults.removeObject(forKey: storageKey)
        try? FileManager.default.removeItem(at: completionMarker)
        let paths = spec.removePaths.isEmpty ? [""] : spec.removePaths
        for path in paths {
            let url = path.isEmpty ? spec.root : spec.root.appendingPathComponent(path)
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func repo(for spec: FluidModelSpec) -> String {
        switch spec.model {
        case .nemotronSpeech:
            return "FluidInference/nemotron-speech-streaming-en-0.6b-coreml"
        case .speakerFocus:
            return "FluidInference/nemotron-3-diarization-coreml"
        case .voiceMatch:
            return "FluidInference/campplus-coreml"
        case .appleSpeech, .speechCleanup:
            return ""
        }
    }
}

// MARK: - On-device self-tests

/// One load + one short silent inference per FluidAudio model. These throw
/// on any load/inference failure (notably on A16, where FluidAudio issue
/// #828 shows some int8 encoders cannot load). Loaded models are locals in
/// each function and are released when it returns.
enum FluidModelSelfTest {
    static func nemotron(root: URL) async throws {
        // `.cpuAndNeuralEngine` first with a time limit, then `.cpuOnly`;
        // `loadModels(from:)` itself probes the int8 encoder with non-zero
        // input and throws if it cannot instantiate on this chip.
        // The first Neural Engine load on a phone can take minutes, because
        // iOS prepares the model for the chip. Later loads are fast.
        let (manager, _) = try await NemotronLoader.loadManager(directory: root, timeout: 240)
        guard let silence = PCMBufferFactory.makeBuffer(samples: [Float](repeating: 0, count: 16_000)) else {
            await manager.cleanup()
            throw SpeechError.modelFailed("Nemotron self-test failed")
        }
        _ = try await manager.process(audioBuffer: silence)
        _ = try await manager.finishWithTokenTimings()
        await manager.cleanup()
    }

    static func speakerFocus(modelsBase: URL) async throws {
        guard let config = SpeakerFocusInstaller.presetConfig else {
            throw SpeechError.modelFailed("Speaker model self-test failed")
        }
        let models = try await Nemotron3Models.loadFromHuggingFace(
            config: config, cacheDirectory: modelsBase, computeUnits: .cpuAndNeuralEngine)
        let diarizer = Nemotron3Diarizer(config: config, models: models)
        diarizer.reset()
        diarizer.appendAudio([Float](repeating: 0, count: 16_000))
        _ = try diarizer.processBufferedAudio()
        _ = try diarizer.finishStream()
        // `diarizer`/`models` go out of scope here; nothing is retained.
        withExtendedLifetime(diarizer) {}
    }

    static func voiceMatch(root: URL) async throws {
        let models = try CampPlusModels.load(from: root)
        let embedder = CampPlusEmbedder(models: models)
        let embedding = try await embedder.embed(audio: [Float](repeating: 0, count: 48_000))
        guard embedding.count == CampPlusEmbedder.embeddingDim,
              embedding.allSatisfy({ $0.isFinite })
        else { throw SpeechError.modelFailed("Voice model self-test failed") }
        withExtendedLifetime(embedder) {}
    }
}

// MARK: - Nemotron streaming ASR (560 ms tier)

/// Downloads the 560 ms tier exactly as FluidAudio's
/// `StreamingNemotronAsrManager.loadModels(to:)` expects it under
/// `Models/nemotron-streaming/560ms/`, except that the tier's own
/// `encoder_int8.mlmodelc` is replaced by `encoder_int8_v2.mlmodelc`
/// from `encoder-v2/560ms/` (see FluidAudio issue #1170 handling).
public final class NemotronInstaller: ModelInstalling, @unchecked Sendable {
    private let base: FluidAudioModelInstaller

    public convenience init(modelsBaseDirectory: URL = ModelsDirectory.default) {
        self.init(modelsBaseDirectory: modelsBaseDirectory, downloader: HuggingFaceDownloader())
    }

    init(modelsBaseDirectory: URL, downloader: any ModelDownloading) {
        let root = modelsBaseDirectory.appendingPathComponent("nemotron-streaming/560ms", isDirectory: true)
        let spec = FluidModelSpec(
            model: .nemotronSpeech,
            root: root,
            requiredPaths: [
                ModelNames.NemotronStreaming.decoderFile,
                ModelNames.NemotronStreaming.jointFile,
                ModelNames.NemotronStreaming.preprocessorFile,
                ModelNames.NemotronStreaming.tokenizer,
                ModelNames.NemotronStreaming.metadata,
                ModelNames.NemotronStreaming.encoderV2File,
            ],
            approximateBytes: 626_000_000,
            plans: [
                .tree(prefix: "nemotron_coreml_560ms") { remote in
                    let local = String(remote.dropFirst("nemotron_coreml_560ms/".count))
                    if local == ModelNames.NemotronStreaming.encoderInt8File { return nil }
                    return local
                },
                .tree(prefix: "encoder-v2/560ms") { remote in
                    let tail = String(remote.dropFirst("encoder-v2/560ms/".count))
                    return "encoder/" + tail
                },
            ],
            version: NemotronInstaller.modelVersion,
            failureMessage: "Nemotron speech model does not run on this device",
            selfTest: { try await FluidModelSelfTest.nemotron(root: root) })
        self.base = FluidAudioModelInstaller(spec: spec, downloader: downloader)
    }

    public var model: ModelID { base.model }
    public var approximateBytes: Int64? { base.approximateBytes }
    public func unavailableReason() async -> String? { await base.unavailableReason() }
    public func isInstalled() async -> Bool { await base.isInstalled() }
    /// Verified files present, regardless of the remembered self-test pass.
    public func hasVerifiedFiles() -> Bool { base.hasVerifiedFiles() }
    public func recordSelfTestPass() { base.recordSelfTestPass() }
    public func install(allowCellular: Bool, progress: @escaping @Sendable (Double) -> Void) async throws { try await base.install(allowCellular: allowCellular, progress: progress) }
    public func remove() async throws { try await base.remove() }

    static func rootDirectory(modelsBase: URL) -> URL {
        modelsBase.appendingPathComponent("nemotron-streaming/560ms", isDirectory: true)
    }

    /// Model build identity; also keys the compute-units diagnostics.
    static let modelVersion = "nemotron-streaming-en-0.6b-560ms-encoder-v2"
}

// MARK: - Nemotron-3 diarizer (speaker focus)

/// Downloads the `fast32-split-w8a8` preset bundle plus the two root
/// `.bin` assets FluidAudio's loader requires, and stamps the weights
/// marker FluidAudio uses to reject stale caches.
public final class SpeakerFocusInstaller: ModelInstalling, @unchecked Sendable {
    private let base: FluidAudioModelInstaller

    public convenience init(modelsBaseDirectory: URL = ModelsDirectory.default) {
        self.init(modelsBaseDirectory: modelsBaseDirectory, downloader: HuggingFaceDownloader())
    }

    init(modelsBaseDirectory: URL, downloader: any ModelDownloading) {
        let config = Nemotron3Config.preset(named: "fast32-split-w8a8")
        let bundle = config?.modelFileName ?? "Nemotron3Diarizer_s32_split_w8a8.mlmodelc"
        let subdirectory = config?.hubSubdirectory ?? "split"
        let bundlePath = "\(subdirectory)/\(bundle)"
        let root = modelsBaseDirectory.appendingPathComponent("nemotron-3-diarization", isDirectory: true)
        let spec = FluidModelSpec(
            model: .speakerFocus,
            root: root,
            requiredPaths: [
                bundlePath,
                ModelNames.Nemotron3.silenceEmbeddingFile,
                ModelNames.Nemotron3.preEncodeProjectionFile,
                ModelNames.Nemotron3.weightsVersionFile,
            ],
            approximateBytes: 102_000_000,
            plans: [
                .tree(prefix: bundlePath) { remote in remote },
                .files([ModelNames.Nemotron3.silenceEmbeddingFile, ModelNames.Nemotron3.preEncodeProjectionFile]),
            ],
            removePaths: [
                bundlePath,
                ModelNames.Nemotron3.silenceEmbeddingFile,
                ModelNames.Nemotron3.preEncodeProjectionFile,
                ModelNames.Nemotron3.weightsVersionFile,
            ],
            markerName: ModelNames.Nemotron3.weightsVersionFile,
            markerContents: ModelNames.Nemotron3.weightsVersion + "\n",
            version: "nemotron3-fast32-split-w8a8-\(ModelNames.Nemotron3.weightsVersion)",
            failureMessage: "Speaker model does not run on this device",
            selfTest: { try await FluidModelSelfTest.speakerFocus(modelsBase: modelsBaseDirectory) })
        self.base = FluidAudioModelInstaller(spec: spec, downloader: downloader)
    }

    public var model: ModelID { base.model }
    public var approximateBytes: Int64? { base.approximateBytes }
    public func unavailableReason() async -> String? { await base.unavailableReason() }
    public func isInstalled() async -> Bool { await base.isInstalled() }
    /// Verified files present, regardless of the remembered self-test pass.
    public func hasVerifiedFiles() -> Bool { base.hasVerifiedFiles() }
    public func recordSelfTestPass() { base.recordSelfTestPass() }
    public func install(allowCellular: Bool, progress: @escaping @Sendable (Double) -> Void) async throws { try await base.install(allowCellular: allowCellular, progress: progress) }
    public func remove() async throws { try await base.remove() }

    static func rootDirectory(modelsBase: URL) -> URL {
        modelsBase.appendingPathComponent("nemotron-3-diarization", isDirectory: true)
    }

    static var presetConfig: Nemotron3Config? {
        Nemotron3Config.preset(named: "fast32-split-w8a8")
    }
}

// MARK: - CAM++ voice matching

/// Downloads the two CAM++ v2 bundles FluidAudio's `CampPlusEmbedder`
/// loads from `Models/campplus/`.
public final class VoiceMatchInstaller: ModelInstalling, @unchecked Sendable {
    private let base: FluidAudioModelInstaller

    public convenience init(modelsBaseDirectory: URL = ModelsDirectory.default) {
        self.init(modelsBaseDirectory: modelsBaseDirectory, downloader: HuggingFaceDownloader())
    }

    init(modelsBaseDirectory: URL, downloader: any ModelDownloading) {
        let root = modelsBaseDirectory.appendingPathComponent("campplus", isDirectory: true)
        let spec = FluidModelSpec(
            model: .voiceMatch,
            root: root,
            requiredPaths: [ModelNames.CampPlus.preprocessorFile, ModelNames.CampPlus.modelFile],
            approximateBytes: 29_500_000,
            plans: [
                .tree(prefix: ModelNames.CampPlus.preprocessorFile) { remote in remote },
                .tree(prefix: ModelNames.CampPlus.modelFile) { remote in remote },
            ],
            version: "campplus-v2",
            failureMessage: "Voice model does not run on this device",
            selfTest: { try await FluidModelSelfTest.voiceMatch(root: root) })
        self.base = FluidAudioModelInstaller(spec: spec, downloader: downloader)
    }

    public var model: ModelID { base.model }
    public var approximateBytes: Int64? { base.approximateBytes }
    public func unavailableReason() async -> String? { await base.unavailableReason() }
    public func isInstalled() async -> Bool { await base.isInstalled() }
    /// Verified files present, regardless of the remembered self-test pass.
    public func hasVerifiedFiles() -> Bool { base.hasVerifiedFiles() }
    public func recordSelfTestPass() { base.recordSelfTestPass() }
    public func install(allowCellular: Bool, progress: @escaping @Sendable (Double) -> Void) async throws { try await base.install(allowCellular: allowCellular, progress: progress) }
    public func remove() async throws { try await base.remove() }

    static func rootDirectory(modelsBase: URL) -> URL {
        modelsBase.appendingPathComponent("campplus", isDirectory: true)
    }
}

// MARK: - Apple Speech assets

/// Installs Apple's on-device SpeechTranscriber assets for one locale
/// through `AssetInventory`. The assets themselves are system-managed and
/// shared between apps; `remove()` only releases this app's reservation.
///
/// `allowCellular` cannot be forced on Apple's downloader. As a
/// best-effort honouring of it, installation is refused while the current
/// network path is reported expensive (cellular) and `allowCellular` is
/// false. The system may still choose its own timing afterwards.
public final class AppleSpeechInstaller: ModelInstalling, @unchecked Sendable {
    private let locale: Locale

    public init(locale: Locale = .current) {
        self.locale = locale
    }

    public var model: ModelID { .appleSpeech }
    public var approximateBytes: Int64? { nil }

    public func unavailableReason() async -> String? {
        guard #available(iOS 26, *) else { return "Apple SpeechAnalyzer requires iOS 26 or later" }
        #if canImport(Speech)
        guard SpeechTranscriber.isAvailable else { return "SpeechTranscriber is not available on this device" }
        if await SpeechTranscriber.supportedLocale(equivalentTo: locale) == nil {
            return "SpeechTranscriber does not support \(locale.identifier)"
        }
        return nil
        #else
        return "Speech framework unavailable"
        #endif
    }

    public func isInstalled() async -> Bool {
        guard #available(iOS 26, *) else { return false }
        #if canImport(Speech)
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return false }
        let transcriber = SpeechTranscriber(locale: supported, preset: .timeIndexedProgressiveTranscription)
        return await AssetInventory.status(forModules: [transcriber]) == .installed
        #else
        return false
        #endif
    }

    public func install(allowCellular: Bool, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard #available(iOS 26, *) else { throw SpeechError.engineUnavailable }
        #if canImport(Speech)
        try Task.checkCancellation()
        if let reason = await unavailableReason() { throw SpeechError.modelFailed(reason) }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechError.languageUnsupported
        }
        if !allowCellular {
            let expensive = await Self.currentPathIsExpensive()
            if expensive {
                throw SpeechError.modelFailed("Cellular downloads are not allowed")
            }
        }
        if await isInstalled() {
            progress(1)
            return
        }
        let transcriber = SpeechTranscriber(locale: supported, preset: .timeIndexedProgressiveTranscription)
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else {
            // No request means the system installed the assets already.
            guard await isInstalled() else { throw SpeechError.modelMissing }
            progress(1)
            return
        }
        let polling = Task {
            while !Task.isCancelled {
                progress(min(1, max(0, request.progress.fractionCompleted)))
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        defer { polling.cancel() }
        try await request.downloadAndInstall()
        try Task.checkCancellation()
        progress(1)
        guard await isInstalled() else { throw SpeechError.modelMissing }
        #endif
    }

    public func remove() async throws {
        guard #available(iOS 26, *) else { return }
        #if canImport(Speech)
        _ = await AssetInventory.release(reservedLocale: locale)
        #endif
    }

    /// Best-effort expensive-path (usually cellular) check with a short
    /// wait for the first path update. Times out as "not expensive".
    static func currentPathIsExpensive() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "iconiq.speech.pathmonitor")
            let gate = OnceGate()
            monitor.pathUpdateHandler = { path in
                if gate.claim() {
                    continuation.resume(returning: path.isExpensive)
                    monitor.cancel()
                }
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 1) {
                if gate.claim() {
                    continuation.resume(returning: false)
                    monitor.cancel()
                }
            }
        }
    }
}

final class OnceGate: @unchecked Sendable {
    private var claimed = false
    private let lock = NSLock()

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
