import Foundation
import IconiqCore
import Network

// Adapted from Hex `ios/HEXMobile/CleanupV3/CleanupV3ModelStore.swift` and
// `CleanupV3Download.swift` (MIT). See THIRD_PARTY_NOTICES.md.

/// Downloads, verifies and installs the cleanup model for `.speechCleanup`:
/// the Hex macOS/iOS zip from release `model-cleanup-tagger-3`, SHA-256 and
/// size pinned below (verified against the downloaded file). The download
/// resumes into a `.partial` file, unpacks with the safe unzipper into a
/// staging folder, validates the bundle, compiles the Core ML model if
/// needed, and moves the folder into place. Cancellation or failure leaves
/// any previous install untouched and removes staging/partial files.
public final class CleanupInstaller: ModelInstalling, @unchecked Sendable {
    public enum InstallerError: Error, Equatable, LocalizedError {
        case waitingForWiFi
        case badStatus(Int)
        case sizeMismatch(got: Int64, expected: Int64)
        case checksumMismatch

        public var errorDescription: String? {
            switch self {
            case .waitingForWiFi:
                "the cleanup model download is waiting for Wi-Fi"
            case .badStatus(let status):
                "cleanup model download failed with HTTP \(status)"
            case .sizeMismatch(let got, let expected):
                "downloaded \(got) bytes for the cleanup model, expected \(expected)"
            case .checksumMismatch:
                "checksum mismatch for the cleanup model"
            }
        }
    }

    /// Bytes in the pinned zip (`HexCleanupTagger-3-macos.zip`).
    public static var modelBytes: Int64 { CleanupModelStore.taggerV3MacOS.bytes }
    /// SHA-256 of the pinned zip, computed from the real file.
    public static var modelSHA256: String { CleanupModelStore.taggerV3MacOS.sha256 }

    static let archiveLimits = CleanupZipArchive.Limits(entries: 64, bytes: 64 << 20)

    typealias ArchiveFetcher = @Sendable (
        _ partial: URL,
        _ progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Void

    private let artifact: CleanupModelStore.Artifact
    private let modelsDir: URL
    private let session: URLSession
    private let downloadURL: URL?
    private let fetcher: ArchiveFetcher?

    public var model: ModelID { .speechCleanup }
    public var approximateBytes: Int64? { artifact.bytes }

    public init(
        modelDirectory: URL? = nil,
        modelsDirectory: URL? = nil,
        downloadURL: URL? = nil,
        session: URLSession = .shared
    ) {
        self.artifact = CleanupModelStore.taggerV3MacOS
        self.modelsDir = modelsDirectory
            ?? modelDirectory?.deletingLastPathComponent()
            ?? CleanupModelStore.modelsDirectory
        self.session = session
        self.downloadURL = downloadURL
        self.fetcher = nil
    }

    /// Test seam: installs a fake artifact delivered by `fetcher`.
    init(
        artifact: CleanupModelStore.Artifact,
        modelsDirectory: URL,
        fetcher: @escaping ArchiveFetcher
    ) {
        self.artifact = artifact
        self.modelsDir = modelsDirectory
        self.session = .shared
        self.downloadURL = nil
        self.fetcher = fetcher
    }

    var targetDirectory: URL {
        modelsDir.appendingPathComponent(artifact.root, isDirectory: true)
    }

    public func unavailableReason() async -> String? {
        nil
    }

    public func isInstalled() async -> Bool {
        CleanupModelStore.isInstalled(in: targetDirectory, requirePin: true, artifact: artifact)
    }

    /// Whether a download may start now: explicit cellular opt-in, or an
    /// unmetered connection (Wi-Fi, not a hotspot or Low Data Mode).
    static func mayDownload(allowCellular: Bool, unmetered: Bool) -> Bool {
        allowCellular || unmetered
    }

    public func install(allowCellular: Bool, progress: @escaping @Sendable (Double) -> Void) async throws {
        if await isInstalled() {
            progress(1)
            return
        }
        if !allowCellular, fetcher == nil {
            guard await Self.currentPathIsUnmetered() else {
                throw InstallerError.waitingForWiFi
            }
        }
        try Task.checkCancellation()

        let fm = FileManager.default
        try CleanupModelStore.prepareModelsDirectory(modelsDir)
        let target = targetDirectory
        if CleanupModelStore.pinMatches(in: target, artifact: artifact),
           CleanupModelStore.isInstalled(in: target, requirePin: true, artifact: artifact) {
            progress(1)
            return
        }

        let partial = artifact.partialURL(in: modelsDir)
        if let existingSize = CleanupModelStore.fileSize(of: partial), existingSize > artifact.bytes {
            try? fm.removeItem(at: partial)
        }

        do {
            if let fetcher {
                try await fetcher(partial) { fraction in
                    progress(min(0.9, max(0, fraction) * 0.9))
                }
            } else {
                try await fetchArchive(to: partial, allowCellular: allowCellular) { fraction in
                    progress(min(0.9, max(0, fraction) * 0.9))
                }
            }
            try Task.checkCancellation()
            try Self.verifyArchive(at: partial, artifact: artifact)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }

        let staging = modelsDir.appendingPathComponent(".\(artifact.name).unpacking", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        do {
            try CleanupZipArchive.unpack(
                archive: partial,
                destination: staging,
                root: artifact.root,
                limits: Self.archiveLimits
            )
            try Task.checkCancellation()
            let extracted = staging.appendingPathComponent(artifact.root, isDirectory: true)
            try Data(artifact.sha256.utf8).write(
                to: extracted.appendingPathComponent(CleanupModelStore.pinName),
                options: .atomic
            )
            guard CleanupModelStore.isInstalled(in: extracted, requirePin: true, artifact: artifact) else {
                throw CleanupModelStore.StoreError.invalidBundle
            }
            CleanupModelStore.excludeFromBackup(extracted)
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: extracted, to: target)
            CleanupModelStore.excludeFromBackup(target)
            try? fm.removeItem(at: staging)
            try? fm.removeItem(at: partial)
        } catch {
            try? fm.removeItem(at: staging)
            try? fm.removeItem(at: partial)
            throw error
        }

        progress(0.95)
        // Compile now so `install` returns only when the model is ready to
        // load. A compile failure keeps the valid installed folder; the
        // tagger retries compilation lazily on load.
        _ = try? CleanupModelStore.resolveCompiledModelURL(in: target)
        try Task.checkCancellation()
        progress(1)
    }

    public func remove() async throws {
        let fm = FileManager.default
        let partial = artifact.partialURL(in: modelsDir)
        let staging = modelsDir.appendingPathComponent(".\(artifact.name).unpacking", isDirectory: true)
        for url in [targetDirectory, partial, staging] where fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
    }

    static func verifyArchive(at archive: URL, artifact: CleanupModelStore.Artifact) throws {
        let got = CleanupModelStore.fileSize(of: archive) ?? 0
        guard got == artifact.bytes else {
            throw InstallerError.sizeMismatch(got: got, expected: artifact.bytes)
        }
        guard try CleanupModelStore.sha256(of: archive) == artifact.sha256 else {
            throw InstallerError.checksumMismatch
        }
    }

    private func fetchArchive(
        to partial: URL,
        allowCellular: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let offset = CleanupModelStore.fileSize(of: partial) ?? 0
        guard offset < artifact.bytes else { return }
        var request = URLRequest(url: downloadURL ?? artifact.downloadURL)
        // Also covers leaving Wi-Fi in the middle of the download.
        request.allowsCellularAccess = allowCellular
        request.allowsExpensiveNetworkAccess = allowCellular
        request.allowsConstrainedNetworkAccess = allowCellular
        if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }
        let writer = try CleanupArchiveWriter(url: partial, offset: offset, expectedBytes: artifact.bytes, progress: progress)
        try await writer.run(request, session: session)
    }

    /// First NWPathMonitor report: satisfied, not expensive, not constrained,
    /// and not on a cellular interface. `--simulate-cellular` reads cellular.
    static func currentPathIsUnmetered() async -> Bool {
        if ProcessInfo.processInfo.arguments.contains("--simulate-cellular") {
            return false
        }
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let gate = CleanupOnceGate()
            monitor.pathUpdateHandler = { path in
                guard gate.claim() else { return }
                let unmetered = path.status == .satisfied
                    && !path.isExpensive
                    && !path.isConstrained
                    && !path.usesInterfaceType(.cellular)
                continuation.resume(returning: unmetered)
            }
            monitor.start(queue: DispatchQueue.global(qos: .utility))
        }
    }
}

private nonisolated final class CleanupArchiveWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private let offset: Int64
    private let expectedBytes: Int64
    private let progress: @Sendable (Double) -> Void
    private var handle: FileHandle?
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?
    private var written: Int64 = 0

    init(
        url: URL,
        offset: Int64,
        expectedBytes: Int64,
        progress: @escaping @Sendable (Double) -> Void
    ) throws {
        self.url = url
        self.offset = offset
        self.expectedBytes = expectedBytes
        self.progress = progress
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
    }

    func run(_ request: URLRequest, session: URLSession) async throws {
        let task = session.dataTask(with: request)
        task.delegate = self
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock { self.continuation = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let opened: Bool = lock.withLock {
            guard status == 200 || status == 206, let handle = try? FileHandle(forWritingTo: url) else {
                failure = CleanupInstaller.InstallerError.badStatus(status)
                return false
            }
            let start = status == 206 ? offset : 0
            written = start
            try? handle.truncate(atOffset: UInt64(start))
            _ = try? handle.seekToEnd()
            self.handle = handle
            return true
        }
        completionHandler(opened ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let fraction: Double? = lock.withLock {
            guard let handle else { return nil }
            do {
                try handle.write(contentsOf: data)
            } catch {
                failure = error
                dataTask.cancel()
                return nil
            }
            written += Int64(data.count)
            return expectedBytes > 0 ? Double(written) / Double(expectedBytes) : nil
        }
        if let fraction {
            progress(fraction)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, result): (CheckedContinuation<Void, Error>?, Error?) = lock.withLock {
            try? handle?.close()
            handle = nil
            let captured = self.continuation
            self.continuation = nil
            return (captured, failure ?? error)
        }
        if let result {
            continuation?.resume(throwing: result)
        } else {
            continuation?.resume()
        }
    }
}
