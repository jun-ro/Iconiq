import CoreML
import CryptoKit
import Foundation

// Adapted from Hex `ios/HEXMobile/CleanupV3/CleanupV3ModelStore.swift` (MIT).
// See THIRD_PARTY_NOTICES.md.

/// Pinned schema-3 model artifact, install location, and content-hashed
/// `.mlmodelc` cache. The model lives in Application Support so it is never
/// bundled and can be removed cleanly.
nonisolated enum CleanupModelStore {
    struct Artifact: Equatable, Sendable {
        let tag: String
        let asset: String
        let bytes: Int64
        let sha256: String
        let root: String
        let name: String

        var downloadURL: URL {
            URL(string: "https://github.com/anomalyco/hex/releases/download/\(tag)/\(asset)") ?? URL(fileURLWithPath: "/")
        }

        func partialURL(in modelsDir: URL) -> URL {
            modelsDir.appendingPathComponent("\(asset).partial", isDirectory: false)
        }
    }

    /// The Hex macOS/iOS zip from release `model-cleanup-tagger-3`. Size and
    /// SHA-256 verified against the downloaded file and the release digest.
    static let taggerV3MacOS = Artifact(
        tag: "model-cleanup-tagger-3",
        asset: "HexCleanupTagger-3-macos.zip",
        bytes: 30_444_561,
        sha256: "7fe0c6d2d0330ad0ed7ceaf82c518cef4c04b12b28dfd12490a7dca9cdc1f603",
        root: "cleanup-v3",
        name: "HexCleanupTagger-3-macos"
    )

    static let packageName = "CleanupTaggerV3.mlpackage"
    static let precompiledName = "CleanupTaggerV3.mlmodelc"
    static let tokenizerName = "tokenizer.json"
    static let runtimeName = "runtime.json"
    static let pinName = ".pin"

    enum StoreError: Error, Equatable, LocalizedError {
        case notInstalled
        case invalidBundle
        case compileFailed(String)

        var errorDescription: String? {
            switch self {
            case .notInstalled:
                "the cleanup model is not installed"
            case .invalidBundle:
                "the cleanup model bundle is invalid"
            case .compileFailed(let message):
                "could not compile the cleanup model: \(message)"
            }
        }
    }

    static var modelsDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("models", isDirectory: true)
    }

    static var defaultDirectory: URL {
        modelsDirectory.appendingPathComponent(taggerV3MacOS.root, isDirectory: true)
    }

    static func prepareModelsDirectory(_ directory: URL = modelsDirectory) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    static func excludeFromBackup(_ folder: URL) {
        var target = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    static func pinMatches(in folder: URL, artifact: Artifact = taggerV3MacOS) -> Bool {
        guard let pin = try? String(contentsOf: folder.appendingPathComponent(pinName), encoding: .utf8) else {
            return false
        }
        return pin == artifact.sha256
    }

    /// Validates an installed schema-3 folder: tokenizer parses, runtime
    /// parses and matches the schema-3 contract, and a Core ML package or
    /// precompiled model is present. A pinned install must also match `.pin`.
    static func isInstalled(
        in folder: URL = defaultDirectory,
        requirePin: Bool = true,
        artifact: Artifact = taggerV3MacOS
    ) -> Bool {
        let fm = FileManager.default
        guard isRegularFile(folder.appendingPathComponent(tokenizerName), fileManager: fm) else {
            return false
        }
        if requirePin && !pinMatches(in: folder, artifact: artifact) {
            return false
        }
        guard let runtimeData = try? Data(contentsOf: folder.appendingPathComponent(runtimeName)),
              (try? CleanupRuntimeConfig.parse(runtimeData)) != nil,
              let tokenizerData = try? Data(contentsOf: folder.appendingPathComponent(tokenizerName)),
              (try? ByteLevelBpeTokenizer.fromJSON(tokenizerData)) != nil else {
            return false
        }
        return isDirectory(folder.appendingPathComponent(packageName), fileManager: fm)
            || isDirectory(folder.appendingPathComponent(precompiledName), fileManager: fm)
            || compiledCandidates(in: folder).contains(where: { isDirectory($0, fileManager: fm) })
    }

    /// Recursive content hash across all filenames and file digests inside
    /// the `.mlpackage`, so weight updates invalidate stale `.mlmodelc` caches.
    static func compiledModelName(in folder: URL, package: String = packageName) throws -> String {
        let packageURL = folder.appendingPathComponent(package, isDirectory: true)
        var hasher = SHA256()
        try hashDirectoryContents(at: packageURL, into: &hasher)
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let stem = package.hasSuffix(".mlpackage")
            ? String(package.dropLast(".mlpackage".count))
            : package
        return "\(stem).\(digest.prefix(16)).mlmodelc"
    }

    static func compiledCandidates(in folder: URL) -> [URL] {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return []
        }
        return entries.filter {
            $0.lastPathComponent.hasPrefix("CleanupTaggerV3.")
                && $0.lastPathComponent.hasSuffix(".mlmodelc")
        }
    }

    private static func hashDirectoryContents(at directory: URL, into hasher: inout SHA256) throws {
        let fm = FileManager.default
        let urls = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for entry in urls {
            hasher.update(data: Data(entry.lastPathComponent.utf8))
            if isDirectory(entry, fileManager: fm) {
                try hashDirectoryContents(at: entry, into: &hasher)
            } else {
                let fileDigest = try sha256(of: entry)
                hasher.update(data: Data(fileDigest.utf8))
            }
        }
    }

    /// Returns the precompiled model if present; otherwise compiles the
    /// `.mlpackage` once into a content-hashed `.mlmodelc` and reuses it.
    static func resolveCompiledModelURL(
        in folder: URL,
        compile: (URL, URL) throws -> Void = compilePackage
    ) throws -> URL {
        let fm = FileManager.default
        guard isRegularFile(folder.appendingPathComponent(tokenizerName), fileManager: fm),
              isRegularFile(folder.appendingPathComponent(runtimeName), fileManager: fm) else {
            throw StoreError.notInstalled
        }
        let precompiled = folder.appendingPathComponent(precompiledName, isDirectory: true)
        if isDirectory(precompiled, fileManager: fm) {
            return precompiled
        }
        let package = folder.appendingPathComponent(packageName, isDirectory: true)
        guard isDirectory(package, fileManager: fm) else {
            throw StoreError.notInstalled
        }

        let name: String
        do {
            name = try compiledModelName(in: folder, package: packageName)
        } catch {
            throw StoreError.compileFailed(error.localizedDescription)
        }
        let target = folder.appendingPathComponent(name, isDirectory: true)
        if isDirectory(target, fileManager: fm) {
            return target
        }

        let staging = folder.appendingPathComponent(".CleanupTaggerV3.compiling", isDirectory: true)
        try? fm.removeItem(at: staging)
        do {
            try compile(package, staging)
            if isDirectory(target, fileManager: fm) {
                try? fm.removeItem(at: staging)
            } else {
                try fm.moveItem(at: staging, to: target)
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw StoreError.compileFailed(error.localizedDescription)
        }

        for entry in compiledCandidates(in: folder) where entry.lastPathComponent != name {
            try? fm.removeItem(at: entry)
        }
        return target
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fileSize(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private static func compilePackage(from source: URL, to destination: URL) throws {
        let box = CleanupCompileResultBox()
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .utility) {
            do {
                let temporary = try await MLModel.compileModel(at: source)
                box.set(.success(temporary))
            } catch {
                box.set(.failure(error))
            }
            done.signal()
        }
        done.wait()
        let temporary = try box.get()
        do {
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    static func isDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    static func isRegularFile(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }
}

private nonisolated final class CleanupCompileResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<URL, Error> = .failure(
        CleanupModelStore.StoreError.compileFailed("the cleanup model did not compile")
    )

    func set(_ value: Result<URL, Error>) {
        lock.withLock { result = value }
    }

    func get() throws -> URL {
        try lock.withLock { try result.get() }
    }
}
