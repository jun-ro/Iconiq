import Foundation
import IconiqCore

/// One file in a Hugging Face model repository, with the path it should
/// occupy inside the local model directory.
public struct RemoteModelFile: Equatable, Sendable {
    public var repo: String
    public var remotePath: String
    public var localPath: String
    public var size: Int64

    public init(repo: String, remotePath: String, localPath: String, size: Int64) {
        self.repo = repo
        self.remotePath = remotePath
        self.localPath = localPath
        self.size = size
    }
}

/// Downloads model files. FluidAudio's own downloader cannot honour
/// `allowCellular` (its public entry points use a shared session), so the
/// installers in this module use this small downloader for FluidAudio's
/// file lists instead. Cancellation is honoured between files and, through
/// `URLSession` task cancellation, during a file.
public protocol ModelDownloading: Sendable {
    func listFiles(repo: String, prefix: String, allowCellular: Bool) async throws -> [RemoteModelFile]
    func download(files: [RemoteModelFile], into root: URL, allowCellular: Bool, progress: @escaping @Sendable (Double) -> Void) async throws
}

public enum ModelDownloadError: Error, Equatable, Sendable {
    case http(Int)
    case sizeMismatch(path: String, expected: Int64, actual: Int64)
    case invalidListing
}

/// Default model cache location. This matches FluidAudio's own default
/// (`Application Support/FluidAudio/Models`) so the engines' loaders find
/// exactly what the installers downloaded.
public enum ModelsDirectory {
    public static var `default`: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }
}

/// Verifies an on-disk model directory and keeps it out of backups.
public enum ModelFileVerifier {
    /// Every required path must be present. A `.mlmodelc` bundle must be a
    /// directory containing `coremldata.bin`; any other path must be a
    /// non-empty regular file.
    public static func isInstalled(at root: URL, requiredPaths: [String]) -> Bool {
        for path in requiredPaths {
            let url = root.appendingPathComponent(path)
            if path.hasSuffix(".mlmodelc") {
                let marker = url.appendingPathComponent("coremldata.bin")
                guard isNonEmptyFile(marker) else { return false }
            } else {
                guard isNonEmptyFile(url) else { return false }
            }
        }
        return true
    }

    static func isNonEmptyFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize, size > 0
        else { return false }
        return true
    }

    /// Sets `isExcludedFromBackup` on the directory and everything in it.
    public static func excludeFromBackup(_ root: URL) {
        setExcluded(root)
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        for case let item as URL in enumerator {
            setExcluded(item)
        }
    }

    private static func setExcluded(_ url: URL) {
        var copy = url
        do {
            var values = try copy.resourceValues(forKeys: [.isExcludedFromBackupKey])
            values.isExcludedFromBackup = true
            try copy.setResourceValues(values)
        } catch {
            // Backup exclusion is best-effort hardening, never fatal.
        }
    }
}

public final class HuggingFaceDownloader: ModelDownloading, @unchecked Sendable {
    private let injectedSession: URLSession?
    private let baseURL: URL

    public init(session: URLSession? = nil, baseURL: URL? = nil) {
        self.injectedSession = session
        self.baseURL = baseURL ?? URL(string: "https://huggingface.co") ?? URL(fileURLWithPath: "/")
    }

    private func configuration(allowCellular: Bool) -> URLSessionConfiguration {
        if let injectedSession { return injectedSession.configuration }
        let configuration = URLSessionConfiguration.default
        configuration.allowsCellularAccess = allowCellular
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        return configuration
    }

    private func session(allowCellular: Bool) -> URLSession {
        if let injectedSession { return injectedSession }
        return URLSession(configuration: configuration(allowCellular: allowCellular))
    }

    // MARK: - Listing

    private struct TreeItem: Decodable {
        var path: String
        var type: String
        var size: Int64?
    }

    public func listFiles(repo: String, prefix: String, allowCellular: Bool) async throws -> [RemoteModelFile] {
        let session = session(allowCellular: allowCellular)
        return try await listFiles(repo: repo, prefix: prefix, session: session)
    }

    private func listFiles(repo: String, prefix: String, session: URLSession) async throws -> [RemoteModelFile] {
        try Task.checkCancellation()
        let encodedPrefix = prefix.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
        var urlString = "\(baseURL.absoluteString)/api/models/\(repo)/tree/main"
        if !prefix.isEmpty { urlString += "/\(encodedPrefix)" }
        guard let url = URL(string: urlString) else { throw ModelDownloadError.invalidListing }

        var files: [RemoteModelFile] = []
        var pageURL: URL? = url
        var visited: Set<URL> = []
        while let current = pageURL {
            guard visited.insert(current).inserted else { break }
            try Task.checkCancellation()
            let (data, response) = try await session.data(from: current)
            guard let http = response as? HTTPURLResponse else { throw ModelDownloadError.invalidListing }
            guard (200..<300).contains(http.statusCode) else { throw ModelDownloadError.http(http.statusCode) }
            let items = try JSONDecoder().decode([TreeItem].self, from: data)
            for item in items {
                if item.type == "directory" {
                    files += try await listFiles(repo: repo, prefix: item.path, session: session)
                } else if item.type == "file" {
                    files.append(RemoteModelFile(repo: repo, remotePath: item.path, localPath: item.path, size: item.size ?? -1))
                }
            }
            pageURL = Self.nextPageURL(from: http)
        }
        return files
    }

    private static func nextPageURL(from response: HTTPURLResponse) -> URL? {
        guard let link = response.value(forHTTPHeaderField: "Link") else { return nil }
        for part in link.split(separator: ",") {
            let pieces = part.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard pieces.count >= 2, pieces.contains(where: { $0.contains("rel=\"next\"") }) else { continue }
            let raw = pieces[0].trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
            return URL(string: raw)
        }
        return nil
    }

    // MARK: - Downloading

    public func download(files: [RemoteModelFile], into root: URL, allowCellular: Bool, progress: @escaping @Sendable (Double) -> Void) async throws {
        let sessionConfiguration = configuration(allowCellular: allowCellular)
        let totalBytes = files.reduce(Int64(0)) { $0 + max(0, $1.size) }
        var completedBytes: Int64 = 0
        var lastEmitted: Double = 0

        func emit(currentBytes: Int64) {
            let fraction: Double
            if totalBytes > 0 {
                fraction = min(1, Double(completedBytes + currentBytes) / Double(totalBytes))
            } else {
                fraction = files.isEmpty ? 1 : Double(completedBytes) / Double(max(1, files.count))
            }
            let clamped = max(lastEmitted, min(1, fraction))
            lastEmitted = clamped
            progress(clamped)
        }

        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for file in files {
                try Task.checkCancellation()
                let destination = root.appendingPathComponent(file.localPath)
                if ModelFileVerifier.isNonEmptyFile(destination),
                   file.size > 0,
                   (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(file.size) {
                    completedBytes += file.size
                    emit(currentBytes: 0)
                    continue
                }
                if file.size == 0 {
                    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if !FileManager.default.fileExists(atPath: destination.path) {
                        FileManager.default.createFile(atPath: destination.path, contents: Data())
                    }
                    emit(currentBytes: 0)
                    continue
                }

                let url = downloadURL(repoPath: file.repo, remotePath: file.remotePath)
                let partial = destination.appendingPathExtension("partial")
                try await downloadFile(url: url, configuration: sessionConfiguration, partial: partial) { written in
                    emit(currentBytes: written)
                }
                try Task.checkCancellation()

                let actual = (try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { Int64($0) } ?? -1
                guard file.size < 0 || actual == file.size else {
                    throw ModelDownloadError.sizeMismatch(path: file.remotePath, expected: file.size, actual: actual)
                }
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: partial, to: destination)
                completedBytes += max(0, file.size)
                emit(currentBytes: 0)
            }
        } catch {
            // Finished files stay, so a lost connection at 90 % does not
            // restart a 600 MB download. The installer writes its marker only
            // after the last file, so a partial set never counts as installed.
            for file in files {
                try? FileManager.default.removeItem(at: root.appendingPathComponent(file.localPath).appendingPathExtension("partial"))
            }
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        progress(1)
    }

    private func downloadURL(repoPath: String, remotePath: String) -> URL {
        let encoded = remotePath.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
        let urlString = "\(baseURL.absoluteString)/\(repoPath)/resolve/main/\(encoded)"
        return URL(string: urlString) ?? baseURL
    }

    private func downloadFile(url: URL, configuration: URLSessionConfiguration, partial: URL, onBytes: @escaping @Sendable (Int64) -> Void) async throws {
        let delegate = DownloadDelegate(partial: partial, onBytes: onBytes)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        // URLSession delegates are session-level, so each file gets its
        // own session built from the caller's configuration (which keeps
        // any injected stub protocol classes in tests).
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: URLRequest(url: url))
        try await withTaskCancellationHandler {
            task.resume()
            try await delegate.wait()
        } onCancel: {
            task.cancel()
        }
    }
}

/// Per-file delegate for `URLSessionDownloadTask` progress. This type is
/// only visible inside the downloader.
final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let partial: URL
    private let onBytes: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var storedContinuation: CheckedContinuation<Void, Error>?
    private var earlyResult: Result<Void, Error>?

    init(partial: URL, onBytes: @escaping @Sendable (Int64) -> Void) {
        self.partial = partial
        self.onBytes = onBytes
    }

    func wait() async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if let earlyResult {
                lock.unlock()
                continuation.resume(with: earlyResult)
                return
            }
            storedContinuation = continuation
            lock.unlock()
        }
    }

    private func resume(with result: Result<Void, Error>) {
        lock.lock()
        if let continuation = storedContinuation {
            storedContinuation = nil
            lock.unlock()
            continuation.resume(with: result)
        } else {
            if earlyResult == nil { earlyResult = result }
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onBytes(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            // An error page is not a model file.
            resume(with: .failure(ModelDownloadError.http(http.statusCode)))
            return
        }
        do {
            try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: partial.path) {
                try FileManager.default.removeItem(at: partial)
            }
            try FileManager.default.moveItem(at: location, to: partial)
            resume(with: .success(()))
        } catch {
            resume(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            resume(with: .failure(error))
        }
    }
}
