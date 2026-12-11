import Foundation
import XCTest
@testable import IconiqSpeech
import IconiqCore

// MARK: - Fakes

final class FakeDownloader: ModelDownloading, @unchecked Sendable {
    var files: [RemoteModelFile]
    var failDownload = false

    init(files: [RemoteModelFile]) { self.files = files }

    func listFiles(repo: String, prefix: String, allowCellular: Bool) async throws -> [RemoteModelFile] {
        files.filter { $0.remotePath.hasPrefix(prefix) }
    }

    func download(files: [RemoteModelFile], into root: URL, allowCellular: Bool, progress: @escaping @Sendable (Double) -> Void) async throws {
        if failDownload { throw SpeechError.modelFailed("download failed") }
        var done = 0
        for file in files {
            let destination = root.appendingPathComponent(file.localPath)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let body = Data(repeating: 0x61, count: max(1, Int(file.size)))
            try body.write(to: destination)
            done += 1
            progress(Double(done) / Double(files.count))
        }
    }
}

final class ProbeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls = 0
    var shouldFail = false

    func run() throws {
        lock.lock()
        calls += 1
        let fail = shouldFail
        lock.unlock()
        if fail { throw SpeechError.modelFailed("probe boom") }
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

final class InstallerTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        suiteName = "iconiq-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("iconiq-installer-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        if let suiteName { defaults.removePersistentDomain(forName: suiteName) }
    }

    private func makeSpec(probe: ProbeCounter, version: String = "v1") -> FluidModelSpec {
        FluidModelSpec(
            model: .nemotronSpeech,
            root: root,
            requiredPaths: ["bundle.mlmodelc", "plain.txt"],
            approximateBytes: 10,
            plans: [.tree(prefix: "repo") { $0.replacingOccurrences(of: "repo/", with: "") }],
            version: version,
            failureMessage: "Model does not run on this device",
            selfTest: { try probe.run() })
    }

    private func fakeFiles() -> [RemoteModelFile] {
        [
            RemoteModelFile(repo: "Test/repo", remotePath: "repo/bundle.mlmodelc/coremldata.bin", localPath: "bundle.mlmodelc/coremldata.bin", size: 4),
            RemoteModelFile(repo: "Test/repo", remotePath: "repo/plain.txt", localPath: "plain.txt", size: 3),
        ]
    }

    func testInstallRunsSelfTestOnceAndRemembersPass() async throws {
        let probe = ProbeCounter()
        let installer = FluidAudioModelInstaller(spec: makeSpec(probe: probe), downloader: FakeDownloader(files: fakeFiles()), defaults: defaults)
        try await installer.install(allowCellular: true) { _ in }
        XCTAssertEqual(probe.callCount, 1)
        let installed = await installer.isInstalled()
        XCTAssertTrue(installed)

        // A fresh installer (new launch, same defaults) must not re-run it.
        let probe2 = ProbeCounter()
        let relaunched = FluidAudioModelInstaller(spec: makeSpec(probe: probe2), downloader: FakeDownloader(files: fakeFiles()), defaults: defaults)
        let relaunchedInstalled = await relaunched.isInstalled()
        XCTAssertTrue(relaunchedInstalled)
        try await relaunched.install(allowCellular: true) { _ in }
        XCTAssertEqual(probe2.callCount, 0)
    }

    func testNewVersionRerunsSelfTest() async throws {
        let probe = ProbeCounter()
        let installer = FluidAudioModelInstaller(spec: makeSpec(probe: probe), downloader: FakeDownloader(files: fakeFiles()), defaults: defaults)
        try await installer.install(allowCellular: true) { _ in }
        XCTAssertEqual(probe.callCount, 1)

        let installerV2 = FluidAudioModelInstaller(spec: makeSpec(probe: probe, version: "v2"), downloader: FakeDownloader(files: fakeFiles()), defaults: defaults)
        let v2Installed = await installerV2.isInstalled()
        XCTAssertFalse(v2Installed)
        try await installerV2.install(allowCellular: true) { _ in }
        XCTAssertEqual(probe.callCount, 2)
    }

    func testSelfTestFailureRemovesFilesAndThrowsShortError() async {
        let probe = ProbeCounter()
        probe.shouldFail = true
        let installer = FluidAudioModelInstaller(spec: makeSpec(probe: probe), downloader: FakeDownloader(files: fakeFiles()), defaults: defaults)
        do {
            try await installer.install(allowCellular: true) { _ in }
            XCTFail("expected modelFailed")
        } catch let error as SpeechError {
            XCTAssertEqual(error, .modelFailed("Model does not run on this device"))
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertFalse(installer.hasVerifiedFiles())
        let stillInstalled = await installer.isInstalled()
        XCTAssertFalse(stillInstalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("plain.txt").path))
    }

    func testCancelledSelfTestKeepsTheDownload() async {
        let spec = FluidModelSpec(
            model: .nemotronSpeech, root: root,
            requiredPaths: ["bundle.mlmodelc", "plain.txt"],
            plans: [.tree(prefix: "repo") { $0.replacingOccurrences(of: "repo/", with: "") }],
            version: "v1", failureMessage: "no",
            selfTest: { throw CancellationError() })
        let installer = FluidAudioModelInstaller(spec: spec, downloader: FakeDownloader(files: fakeFiles()), defaults: defaults)
        do {
            try await installer.install(allowCellular: true) { _ in }
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(installer.hasVerifiedFiles())
        let installed = await installer.isInstalled()
        XCTAssertFalse(installed)
    }

    func testFilesWithoutCompletionMarkerAreNotInstalled() throws {
        let installer = FluidAudioModelInstaller(spec: makeSpec(probe: ProbeCounter()), downloader: FakeDownloader(files: []), defaults: defaults)
        let bundle = root.appendingPathComponent("bundle.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: bundle.appendingPathComponent("coremldata.bin"))
        try Data("y".utf8).write(to: root.appendingPathComponent("plain.txt"))
        XCTAssertFalse(installer.hasVerifiedFiles())
    }

    func testVerifier() throws {
        let bundle = root.appendingPathComponent("bundle.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        XCTAssertFalse(ModelFileVerifier.isInstalled(at: root, requiredPaths: ["bundle.mlmodelc"]))
        try Data("x".utf8).write(to: bundle.appendingPathComponent("coremldata.bin"))
        XCTAssertTrue(ModelFileVerifier.isInstalled(at: root, requiredPaths: ["bundle.mlmodelc"]))
        try Data().write(to: root.appendingPathComponent("plain.txt"))
        XCTAssertFalse(ModelFileVerifier.isInstalled(at: root, requiredPaths: ["bundle.mlmodelc", "plain.txt"]))
        try Data("y".utf8).write(to: root.appendingPathComponent("plain.txt"))
        XCTAssertTrue(ModelFileVerifier.isInstalled(at: root, requiredPaths: ["bundle.mlmodelc", "plain.txt"]))
    }

    func testBackupExclusion() throws {
        let dir = root.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("z".utf8).write(to: dir.appendingPathComponent("f.txt"))
        ModelFileVerifier.excludeFromBackup(root)
        let niled: Bool
        do {
            let values = try dir.appendingPathComponent("f.txt").resourceValues(forKeys: [.isExcludedFromBackupKey])
            niled = values.isExcludedFromBackup == true
        } catch {
            niled = false
        }
        XCTAssertTrue(niled)
    }

    func testRemoveClearsPass() async throws {
        let probe = ProbeCounter()
        let installer = FluidAudioModelInstaller(spec: makeSpec(probe: probe), downloader: FakeDownloader(files: fakeFiles()), defaults: defaults)
        try await installer.install(allowCellular: true) { _ in }
        let installedBeforeRemove = await installer.isInstalled()
        XCTAssertTrue(installedBeforeRemove)
        try await installer.remove()
        let installedAfterRemove = await installer.isInstalled()
        XCTAssertFalse(installedAfterRemove)
    }
}

// MARK: - Stubbed HTTP download

final class StubURLProtocol: URLProtocol {
    static var routes: [String: (Data, Int)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.absoluteString ?? ""
        for (suffix, (data, code)) in Self.routes.sorted(by: { $0.key.count > $1.key.count }) where path.hasSuffix(suffix) || path.contains(suffix) {
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class HuggingFaceDownloaderTests: XCTestCase {
    func testFailedDownloadKeepsFinishedFiles() async throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        StubURLProtocol.routes = ["/Test/repo/resolve/main/first.bin": (Data("abcd".utf8), 200)]
        defer { StubURLProtocol.routes = [:] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let downloader = HuggingFaceDownloader(session: URLSession(configuration: configuration))
        let files = ["first.bin", "second.bin"].map {
            RemoteModelFile(repo: "Test/repo", remotePath: $0, localPath: $0, size: 4)
        }
        do {
            try await downloader.download(files: files, into: rootURL, allowCellular: false) { _ in }
            XCTFail("expected HTTP 404")
        } catch {
            XCTAssertEqual(error as? ModelDownloadError, .http(404))
        }
        XCTAssertEqual(try Data(contentsOf: rootURL.appendingPathComponent("first.bin")), Data("abcd".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rootURL.appendingPathComponent("second.bin").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rootURL.appendingPathComponent("second.bin.partial").path))
    }

    func testListAndDownloadWithStubbedSession() async throws {
        var rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let treePrefix = try JSONSerialization.data(withJSONObject: [
            ["path": "prefix/bundle.mlmodelc", "type": "directory", "size": 0],
        ])
        let treeBundle = try JSONSerialization.data(withJSONObject: [
            ["path": "prefix/bundle.mlmodelc/coremldata.bin", "type": "file", "size": 4],
        ])
        StubURLProtocol.routes = [
            "/api/models/Test/repo/tree/main/prefix/bundle.mlmodelc": (treeBundle, 200),
            "/api/models/Test/repo/tree/main/prefix": (treePrefix, 200),
            "/Test/repo/resolve/main/prefix/bundle.mlmodelc/coremldata.bin": (Data("abcd".utf8), 200),
        ]
        defer { StubURLProtocol.routes = [:] }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let downloader = HuggingFaceDownloader(session: session)
        let files = try await downloader.listFiles(repo: "Test/repo", prefix: "prefix", allowCellular: false)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files.first?.remotePath, "prefix/bundle.mlmodelc/coremldata.bin")
        XCTAssertEqual(files.first?.size, 4)

        var progressValues: [Double] = []
        let mapped = files.map { RemoteModelFile(repo: $0.repo, remotePath: $0.remotePath, localPath: "bundle.mlmodelc/coremldata.bin", size: $0.size) }
        try await downloader.download(files: mapped, into: rootURL, allowCellular: false) { progressValues.append($0) }
        let body = try Data(contentsOf: rootURL.appendingPathComponent("bundle.mlmodelc/coremldata.bin"))
        XCTAssertEqual(String(data: body, encoding: .utf8), "abcd")
        XCTAssertEqual(progressValues.last ?? -1, 1.0, accuracy: 0.0001)
        XCTAssertTrue(progressValues.allSatisfy { $0 >= 0 && $0 <= 1 })
    }
}
