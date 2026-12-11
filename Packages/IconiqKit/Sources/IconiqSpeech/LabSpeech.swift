import AVFoundation
import CoreML
import FluidAudio
import Foundation

/// Throwaway diagnostic wrapper used only by the Iconiq Lab app.
///
/// Wraps exactly the FluidAudio 0.18.6 streaming APIs the lab needs:
/// `StreamingNemotronAsrManager` (560 ms / 1120 ms, `encoder_int8_v2`, fix for
/// FluidAudio issue #1170) and `StreamingUnifiedAsrManager` (Parakeet Unified
/// streaming, fp16 encoder, 70_7_7 context ≈ 1.12 s latency; fp16 because the
/// int8 Unified encoder cannot load on A16 — issue #828).
public enum LabComputeUnits: String, Sendable {
    case cpuAndNeuralEngine
    case cpuOnly

    var mlComputeUnits: MLComputeUnits {
        switch self {
        case .cpuAndNeuralEngine: return .cpuAndNeuralEngine
        case .cpuOnly: return .cpuOnly
        }
    }
}

public enum LabModelFamily: Sendable {
    case nemotron(milliseconds: Int)
    case parakeetUnifiedFp16_70_7_7

    var repo: Repo {
        switch self {
        case .nemotron(let ms):
            return ms == 1120 ? .nemotronStreaming1120 : .nemotronStreaming560
        case .parakeetUnifiedFp16_70_7_7:
            return .parakeetUnified
        }
    }

    /// Hugging Face repo folder used as the on-disk cache directory name.
    public var folderName: String { repo.folderName }
}

public struct LabModelSpec: Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    /// Size shown before downloading (approximate; the real on-disk size is
    /// measured and shown after the download finishes).
    public let expectedSizeText: String
    public let family: LabModelFamily
    public let computeUnits: LabComputeUnits

    public init(id: String, title: String, subtitle: String, expectedSizeText: String, family: LabModelFamily, computeUnits: LabComputeUnits) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.expectedSizeText = expectedSizeText
        self.family = family
        self.computeUnits = computeUnits
    }
}

public enum LabSpeechError: Error, LocalizedError {
    case incompleteCache(problems: [String])
    case notLoaded

    public var errorDescription: String? {
        switch self {
        case .incompleteCache(let problems):
            return "Model cache is incomplete: " + problems.joined(separator: "; ")
        case .notLoaded:
            return "No model is loaded."
        }
    }
}

/// One streaming manager at a time. Loading a new model first releases the
/// previous one (`cleanup()`), so two ~600 MB–1.2 GB models never coexist.
public actor LabSpeechEngine {
    private enum Loaded {
        case nemotron(StreamingNemotronAsrManager)
        case unified(StreamingUnifiedAsrManager)
    }

    private var loaded: Loaded?
    private var partialHandler: (@Sendable (String) -> Void)?

    public init() {}

    // MARK: - Memory (phys_footprint, the figure Xcode's memory gauge shows)

    public static func physicalFootprintBytes() -> UInt64? {
        SystemInfo.currentPhysicalFootprintBytes()
    }

    public static func peakPhysicalFootprintBytes() -> UInt64? {
        SystemInfo.peakPhysicalFootprintBytes()
    }

    // MARK: - Paths

    public static var modelsBaseDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    public static func cacheDirectory(for spec: LabModelSpec) -> URL {
        modelsBaseDirectory.appendingPathComponent(spec.family.folderName, isDirectory: true)
    }

    /// Total bytes of files under a model cache directory (0 when absent).
    public static func onDiskSize(at directory: URL) -> Int64 {
        guard let items = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let item as URL in items {
            if let size = try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    // MARK: - Cache validation (issue #819: an interrupted download must not
    // look like a finished one)

    private static func isCompleteModel(_ bundle: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: bundle.appendingPathComponent("coremldata.bin").path),
              fm.fileExists(atPath: bundle.appendingPathComponent("weights/weight.bin").path)
        else { return false }
        let weight = bundle.appendingPathComponent("weights/weight.bin")
        let size = (try? weight.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return (size ?? 0) > 0
    }

    /// Problems that mean "this cache cannot be trusted": a `.mlmodelc`
    /// bundle missing its root `coremldata.bin` / weights, or any leftover
    /// `*.partial` staging file from an interrupted download.
    public static func cacheProblems(at cacheDir: URL, family: LabModelFamily) -> [String] {
        let fm = FileManager.default
        var problems: [String] = []
        var requiredFiles: [String] = []
        var encoderAlternatives: [String] = []

        switch family {
        case .nemotron:
            requiredFiles = [
                ModelNames.NemotronStreaming.decoderFile,
                ModelNames.NemotronStreaming.jointFile,
                ModelNames.NemotronStreaming.tokenizer,
            ]
            encoderAlternatives = [
                ModelNames.NemotronStreaming.encoderV2File,
                ModelNames.NemotronStreaming.encoderInt8File,
            ]
        case .parakeetUnifiedFp16_70_7_7:
            requiredFiles = [
                "parakeet_unified_encoder_streaming_70_7_7.mlmodelc",
                "parakeet_unified_decoder.mlmodelc",
                "parakeet_unified_joint_decision_single_step.mlmodelc",
                "vocab.json",
            ]
        }

        for file in requiredFiles {
            let path = cacheDir.appendingPathComponent(file)
            if !fm.fileExists(atPath: path.path) {
                problems.append("missing \(file)")
            } else if file.hasSuffix(".mlmodelc"), !isCompleteModel(path) {
                problems.append("incomplete bundle \(file) (missing coremldata.bin or weights/weight.bin)")
            }
        }

        if !encoderAlternatives.isEmpty {
            let complete = encoderAlternatives.contains {
                isCompleteModel(cacheDir.appendingPathComponent($0))
            }
            if !complete {
                problems.append("missing complete encoder (encoder_int8_v2.mlmodelc or encoder_int8.mlmodelc)")
            }
        }

        if let items = fm.enumerator(at: cacheDir, includingPropertiesForKeys: nil) {
            for case let item as URL in items where item.pathExtension == "partial" {
                problems.append("partial download left behind: \(item.lastPathComponent)")
            }
        }
        return problems
    }

    private static func hasCorruptCache(at cacheDir: URL, family: LabModelFamily) -> Bool {
        guard FileManager.default.fileExists(atPath: cacheDir.path) else { return false }
        let problems = cacheProblems(at: cacheDir, family: family)
        // A merely-absent cache is fine (first download). Anything present
        // but broken — incomplete bundle or leftover .partial — is purged.
        return problems.contains { $0.hasPrefix("incomplete") || $0.hasPrefix("partial") }
    }

    // MARK: - Download

    /// Downloads (if needed) and validates the model files for `spec`.
    /// A cache left broken by an interrupted download is deleted and the
    /// download retried cleanly once (issue #819) instead of failing forever.
    public func download(spec: LabModelSpec, progress: (@Sendable (Double, String) -> Void)? = nil) async throws {
        let cacheDir = Self.cacheDirectory(for: spec)
        let baseDir = Self.modelsBaseDirectory

        if Self.hasCorruptCache(at: cacheDir, family: spec.family) {
            try? FileManager.default.removeItem(at: cacheDir)
        }

        try await downloadOnce(spec: spec, cacheDir: cacheDir, baseDir: baseDir, progress: progress)

        var problems = Self.cacheProblems(at: cacheDir, family: spec.family)
        if !problems.isEmpty {
            // Broken or partial download: purge everything and retry cleanly once.
            try? FileManager.default.removeItem(at: cacheDir)
            try await downloadOnce(spec: spec, cacheDir: cacheDir, baseDir: baseDir, progress: progress)
            problems = Self.cacheProblems(at: cacheDir, family: spec.family)
        }
        guard problems.isEmpty else {
            throw LabSpeechError.incompleteCache(problems: problems)
        }
    }

    private func downloadOnce(spec: LabModelSpec, cacheDir: URL, baseDir: URL, progress: (@Sendable (Double, String) -> Void)?) async throws {
        let handler: ProgressHandler? = progress.map { report in
            { (value: DownloadProgress) in
                report(value.fractionCompleted, Self.describePhase(value.phase))
            }
        }

        switch spec.family {
        case .nemotron(let ms):
            // Same variant the manager itself uses ("without-encoder"): the
            // tier download skips encoder_int8 because loadModels fetches
            // encoder_int8_v2 (issue #1170) separately via ensureEncoderV2,
            // replicated below.
            try await ModelHub.download(
                spec.family.repo, to: baseDir, variant: "without-encoder",
                progressHandler: handler)
            try await downloadNemotronEncoderV2(milliseconds: ms, repo: spec.family.repo, cacheDir: cacheDir, handler: handler)
        case .parakeetUnifiedFp16_70_7_7:
            try await ModelHub.download(
                spec.family.repo, to: baseDir, variant: "fp16",
                additionalModelNames: ["parakeet_unified_encoder_streaming_70_7_7.mlmodelc"],
                progressHandler: handler)
        }
    }

    private static func describePhase(_ phase: DownloadPhase) -> String {
        switch phase {
        case .listing:
            return "Listing files…"
        case .downloading(let completed, let total):
            return "Downloading file \(completed) of \(total)…"
        case .compiling(let name):
            return "Compiling \(name)…"
        }
    }

    /// Replication of `StreamingNemotronAsrManager.ensureEncoderV2` /
    /// `downloadEncoderV2` (internal in FluidAudio): fetch
    /// `encoder-v2/<tier>ms/encoder_int8_v2.mlmodelc` and move it next to the
    /// tier's other bundles. Falls back to a complete cached
    /// `encoder_int8.mlmodelc`, exactly like the manager.
    private func downloadNemotronEncoderV2(
        milliseconds ms: Int, repo: Repo, cacheDir: URL, handler: ProgressHandler?
    ) async throws {
        let v2File = ModelNames.NemotronStreaming.encoderV2File
        let v2Path = cacheDir.appendingPathComponent(v2File)
        if Self.isCompleteModel(v2Path) { return }

        let subdirectory = "encoder-v2/\(ms)ms"
        do {
            try await ModelHub.download(repo, subdirectory: subdirectory, to: cacheDir, progressHandler: handler)
        } catch {
            let v1Path = cacheDir.appendingPathComponent(ModelNames.NemotronStreaming.encoderInt8File)
            if Self.isCompleteModel(v1Path) { return }
            throw error
        }

        let staged = cacheDir.appendingPathComponent(subdirectory)
            .appendingPathComponent(v2Path.lastPathComponent)
        let fm = FileManager.default
        guard fm.fileExists(atPath: staged.path) else { return }
        if fm.fileExists(atPath: v2Path.path) {
            try fm.removeItem(at: v2Path)
        }
        try fm.createDirectory(at: v2Path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: staged, to: v2Path)
        try? fm.removeItem(at: cacheDir.appendingPathComponent("encoder-v2"))
    }

    // MARK: - Load / release

    /// Loads the model from disk with the requested compute units. Any
    /// previously loaded model is released first.
    public func load(spec: LabModelSpec) async throws {
        await releaseLoaded()
        let cacheDir = Self.cacheDirectory(for: spec)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = spec.computeUnits.mlComputeUnits

        switch spec.family {
        case .nemotron(let ms):
            let chunkSize: NemotronChunkSize = ms == 1120 ? .ms1120 : .ms560
            let manager = StreamingNemotronAsrManager(
                configuration: configuration, requestedChunkSize: chunkSize)
            if let partialHandler {
                await manager.setPartialCallback(partialHandler)
            }
            try await manager.loadModels(from: cacheDir)
            loaded = .nemotron(manager)
        case .parakeetUnifiedFp16_70_7_7:
            // 70 left / 7 chunk / 7 right encoder frames = (7+7) × 80 ms
            // ≈ 1.12 s theoretical latency.
            let config = UnifiedConfig(leftFrames: 70, chunkFrames: 7, rightFrames: 7)
            let manager = StreamingUnifiedAsrManager(
                configuration: configuration, config: config, encoderPrecision: .fp16)
            if let partialHandler {
                await manager.setPartialTranscriptCallback(partialHandler)
            }
            try await manager.loadModels(from: cacheDir)
            loaded = .unified(manager)
        }
    }

    public func releaseLoaded() async {
        switch loaded {
        case .nemotron(let manager):
            await manager.cleanup()
        case .unified(let manager):
            await manager.cleanup()
        case nil:
            break
        }
        loaded = nil
    }

    public var hasLoadedModel: Bool { loaded != nil }

    // MARK: - Streaming

    public func setPartialHandler(_ handler: (@Sendable (String) -> Void)?) {
        partialHandler = handler
    }

    /// Re-attaches the stored partial handler to a freshly loaded manager.
    public func attachPartialHandlerToLoaded() async {
        guard let partialHandler else { return }
        switch loaded {
        case .nemotron(let manager):
            await manager.setPartialCallback(partialHandler)
        case .unified(let manager):
            await manager.setPartialTranscriptCallback(partialHandler)
        case nil:
            break
        }
    }

    public func reset() async throws {
        switch loaded {
        case .nemotron(let manager):
            await manager.reset()
        case .unified(let manager):
            try await manager.reset()
        case nil:
            throw LabSpeechError.notLoaded
        }
    }

    public func appendAudio(_ buffer: AVAudioPCMBuffer) async throws {
        switch loaded {
        case .nemotron(let manager):
            try await manager.appendAudio(buffer)
        case .unified(let manager):
            try await manager.appendAudio(buffer)
        case nil:
            throw LabSpeechError.notLoaded
        }
    }

    public func processBufferedAudio() async throws {
        switch loaded {
        case .nemotron(let manager):
            try await manager.processBufferedAudio()
        case .unified(let manager):
            try await manager.processBufferedAudio()
        case nil:
            throw LabSpeechError.notLoaded
        }
    }

    public func finish() async throws -> String {
        switch loaded {
        case .nemotron(let manager):
            return try await manager.finish()
        case .unified(let manager):
            return try await manager.finish()
        case nil:
            throw LabSpeechError.notLoaded
        }
    }

    public func partialTranscript() async -> String {
        switch loaded {
        case .nemotron(let manager):
            return await manager.getPartialTranscript()
        case .unified(let manager):
            return await manager.getPartialTranscript()
        case nil:
            return ""
        }
    }
}
