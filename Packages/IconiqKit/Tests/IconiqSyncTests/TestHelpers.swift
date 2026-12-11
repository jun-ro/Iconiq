import Foundation
import XCTest
@testable import IconiqSync
import IconiqCore

struct RecordedRequest: Sendable {
    var method: String
    var url: URL
    var headers: [String: String]
    var body: Data
    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

struct StubResponse {
    var status: Int = 200
    var headers: [String: String] = [:]
    var body: Data = Data()
    var error: Error? = nil
    static func json(_ status: Int, _ object: [String: Any]) -> StubResponse {
        StubResponse(status: status, headers: ["Content-Type": "application/json"],
                     body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }
}

/// URLProtocol stub: records every request, answers from a per-test handler. No real network.
final class StubURLProtocol: URLProtocol {
    static var handler: (@Sendable (RecordedRequest) -> StubResponse)?
    private(set) static var recorded: [RecordedRequest] = []
    private static let lock = NSLock()

    static func reset(handler: @escaping @Sendable (RecordedRequest) -> StubResponse) {
        lock.withLock {
            self.handler = handler
            recorded = []
        }
    }

    static func requests() -> [RecordedRequest] { lock.withLock { recorded } }
    static func methods() -> [String] { requests().map(\.method) }

    static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 8192
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let recordedRequest = RecordedRequest(method: request.httpMethod ?? "GET", url: request.url!,
                                              headers: request.allHTTPHeaderFields ?? [:],
                                              body: Self.readBody(from: request))
        Self.lock.withLock { Self.recorded.append(recordedRequest) }
        guard let handler = Self.lock.withLock({ Self.handler }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        let response = handler(recordedRequest)
        if let error = response.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let http = HTTPURLResponse(url: recordedRequest.url, statusCode: response.status,
                                   httpVersion: "HTTP/1.1", headerFields: response.headers)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

func stubSession(delegate: URLSessionDelegate? = nil) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubURLProtocol.self]
    configuration.timeoutIntervalForRequest = 10
    return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
}

func tempFile(named name: String = "file.txt", contents: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("IconiqSyncTests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent(name)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: url)
    return url
}

// MARK: - Fake session store

final class FakeSessionStore: SessionStoring, @unchecked Sendable {
    private let lock = NSLock()
    var metas: [UUID: SessionMeta] = [:]
    var segments: [UUID: [TranscriptSegment]] = [:]
    var notesMap: [UUID: LectureNotes] = [:]
    let root: URL

    init() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("IconiqFakeStore-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func addSession(_ meta: SessionMeta, segments: [TranscriptSegment] = [], notes: LectureNotes? = nil,
                    mediaFiles: [(String, String)] = []) throws {
        lock.withLock {
            metas[meta.id] = meta
            self.segments[meta.id] = segments
            if let notes { notesMap[meta.id] = notes }
        }
        let media = try mediaDirectoryURL(meta.id)
        for (name, contents) in mediaFiles {
            let url = media.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
    }

    func list() async throws -> [SessionMeta] { lock.withLock { Array(metas.values) } }
    func load(_ id: UUID) async throws -> SessionMeta {
        guard let meta = lock.withLock({ metas[id] }) else { throw StubStoreError.notFound }
        return meta
    }
    func save(_ meta: SessionMeta) async throws { lock.withLock { metas[meta.id] = meta } }
    func delete(_ id: UUID) async throws { lock.withLock { metas[id] = nil } }
    func append(_ segments: [TranscriptSegment], to id: UUID) async throws {
        lock.withLock { self.segments[id, default: []].append(contentsOf: segments) }
    }
    func transcript(_ id: UUID) async throws -> [TranscriptSegment] { lock.withLock { segments[id] ?? [] } }
    func notes(_ id: UUID) async throws -> LectureNotes? { lock.withLock { notesMap[id] } }
    func save(_ notes: LectureNotes, for id: UUID) async throws { lock.withLock { notesMap[id] = notes } }
    func plan(_ id: UUID) async throws -> ScenePlan? { nil }
    func save(_ plan: ScenePlan, for id: UUID) async throws {}
    func mediaDirectoryURL(_ id: UUID) throws -> URL {
        let url = root.appendingPathComponent(id.uuidString).appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    func mediaDirectory(_ id: UUID) async throws -> URL { try mediaDirectoryURL(id) }
    func voices() async throws -> [VoiceProfile] { [] }
    func save(_ voices: [VoiceProfile]) async throws {}
}

enum StubStoreError: Error { case notFound }

final class FakeNetwork: SyncNetworkMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var wifi: Bool
    init(wifi: Bool) { self.wifi = wifi }
    func setWiFi(_ value: Bool) { lock.withLock { wifi = value } }
    func isOnWiFi() async -> Bool { lock.withLock { wifi } }
}

final class FakeDestination: SyncDestination, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var uploads: [(path: String, data: Data)] = []
    private(set) var checkCalls = 0
    var checkError: Error?
    var failOncePathContains: String?
    var gateOpen = true
    private var gateContinuations: [CheckedContinuation<Void, Never>] = []
    private var inFlight = 0
    private(set) var maxConcurrent = 0

    func releaseGate() {
        let continuations = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            gateOpen = true
            let pending = gateContinuations
            gateContinuations = []
            return pending
        }
        continuations.forEach { $0.resume() }
    }

    func check() async throws {
        lock.withLock { checkCalls += 1 }
        if let checkError { throw checkError }
    }

    func upload(_ file: URL, to remotePath: String) async throws {
        let shouldWait = lock.withLock { () -> Bool in
            inFlight += 1
            maxConcurrent = max(maxConcurrent, inFlight)
            return !gateOpen
        }
        defer { lock.withLock { inFlight -= 1 } }
        if shouldWait {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let alreadyOpen = lock.withLock { () -> Bool in
                    if gateOpen { return true }
                    gateContinuations.append(continuation)
                    return false
                }
                if alreadyOpen { continuation.resume() }
            }
        }
        let fail = lock.withLock { () -> Bool in
            if let needle = failOncePathContains, remotePath.contains(needle) {
                failOncePathContains = nil
                return true
            }
            return false
        }
        if fail { throw SyncError.server(status: 500) }
        let data = (try? Data(contentsOf: file)) ?? Data()
        lock.withLock { uploads.append((remotePath, data)) }
    }

    func uploadedPaths() -> [String] { lock.withLock { uploads.map(\.path) } }
    func data(forPathSuffix suffix: String) -> Data? {
        lock.withLock { uploads.first { $0.path.hasSuffix(suffix) }?.data }
    }
}

// MARK: - Fake Google Drive server over the stub

final class FakeDriveServer: @unchecked Sendable {
    private let lock = NSLock()
    private var nextID = 0
    var rootID: String?
    var foldersByPathValue: [String: String] = [:] // appProperties iconiqFolder value -> id (includes parent in key via path)
    var files: [String: (id: String, parent: String, name: String, data: Data)] = [:] // key parent/name
    var uploads: [String: (existingID: String?, total: Int64, received: [Int: Data])] = [:]
    var initiateCount = 0
    var quotaOnInitiate = false
    var alwaysUnauthorized = false

    private func newID(_ prefix: String) -> String {
        nextID += 1
        return "\(prefix)-\(nextID)"
    }

    func handle(_ request: RecordedRequest) -> StubResponse {
        if alwaysUnauthorized { return StubResponse(status: 401, body: Data(#"{"error":"unauthorized"}"#.utf8)) }
        let url = request.url
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query: [String: String] = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).compactMap {
            guard let value = $0.value else { return nil }
            return ($0.name, value)
        })
        let path = url.path

        if url.host() == "upload.example" {
            return handleChunk(request)
        }
        if request.method == "GET", path == "/drive/v3/files" {
            let q = query["q"] ?? ""
            if q.contains("iconiqRoot") {
                if let rootID = lock.withLock({ rootID }) {
                    return .json(200, ["files": [["id": rootID, "name": "Iconiq"]]])
                }
                return .json(200, ["files": []])
            }
            if q.contains("iconiqFolder") {
                let value = Self.quotedValue(in: q, after: "value='") ?? ""
                if let id = lock.withLock({ foldersByPathValue[value] }) {
                    return .json(200, ["files": [["id": id, "name": value]]])
                }
                return .json(200, ["files": []])
            }
            if q.contains("in parents") {
                let parent = Self.firstQuoted(in: q) ?? ""
                let name = Self.quotedValue(in: q, after: "name='") ?? ""
                if let file = lock.withLock({ files["\(parent)/\(name)"] }) {
                    return .json(200, ["files": [["id": file.id, "name": name]]])
                }
                return .json(200, ["files": []])
            }
            return .json(200, ["files": []])
        }
        if request.method == "POST", path == "/drive/v3/files" {
            let json = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]) ?? [:]
            let props = json["appProperties"] as? [String: String] ?? [:]
            if let key = props["iconiqRoot"] {
                let id = lock.withLock { () -> String in
                    if let existing = rootID { return existing }
                    let created = newID("root")
                    rootID = created
                    return created
                }
                _ = key
                return .json(200, ["id": id])
            }
            if let folderValue = props["iconiqFolder"] {
                let id = lock.withLock { foldersByPathValue[folderValue] ?? { let created = newID("folder"); foldersByPathValue[folderValue] = created; return created }() }
                return .json(200, ["id": id])
            }
            return .json(200, ["id": lock.withLock { newID("folder") }])
        }
        if path.hasPrefix("/upload/drive/v3/files") {
            return handleInitiate(request, path: path)
        }
        return StubResponse(status: 404, body: Data())
    }

    private func handleInitiate(_ request: RecordedRequest, path: String) -> StubResponse {
        if quotaOnInitiate {
            return StubResponse(status: 403, body: Data(#"{"error":{"errors":[{"reason":"quotaExceeded","message":"Quota exceeded"}]}}"#.utf8))
        }
        lock.withLock { initiateCount += 1 }
        let json = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]) ?? [:]
        let name = json["name"] as? String ?? "file"
        let parents = json["parents"] as? [String] ?? []
        let existingID: String? = path.contains("/upload/drive/v3/files/") ? String(path.split(separator: "/").last ?? "") : nil
        let sessionID = lock.withLock { newID("session") }
        let total = Int64(request.header("X-Upload-Content-Length") ?? "0") ?? 0
        let parentKey: String
        if let existingID {
            parentKey = lock.withLock { files.first { $0.value.id == existingID }?.key ?? "" }
        } else {
            parentKey = "\(parents.first ?? "")/\(name)"
        }
        lock.withLock {
            uploads[sessionID] = (existingID, total, [:])
            if existingID == nil && !parentKey.hasPrefix("/") {
                files[parentKey] = (newID("file"), parents.first ?? "", name, Data())
            }
        }
        if existingID == nil {
            // remember which parent/name this session writes to via a synthetic key
            lock.withLock { uploads[sessionID] = (existingID, total, [:]) }
        }
        // Stash session -> file key inside uploads using a side map encoded in received count key -1? Simpler: keep mapping in files dict via session id stored below.
        sessionKeys[sessionID] = parentKey
        return StubResponse(status: 200, headers: ["Location": "https://upload.example/\(sessionID)"], body: Data("{}".utf8))
    }

    private var sessionKeys: [String: String] = [:]

    private func handleChunk(_ request: RecordedRequest) -> StubResponse {
        let sessionID = request.url.lastPathComponent
        let range = request.header("Content-Range") ?? ""
        if range.contains("*/") {
            let received = lock.withLock { uploads[sessionID]?.received.values.reduce(0) { $0 + $1.count } ?? 0 }
            if received == 0 { return StubResponse(status: 308, body: Data()) }
            return StubResponse(status: 308, headers: ["Range": "bytes=0-\(received - 1)"], body: Data())
        }
        // bytes a-b/total
        let parts = range.replacingOccurrences(of: "bytes ", with: "").split(separator: "-")
        guard parts.count == 2, let start = Int(parts[0]) else {
            return StubResponse(status: 400, body: Data())
        }
        let endTotal = parts[1].split(separator: "/")
        let end = Int(endTotal[0]) ?? start
        lock.withLock { uploads[sessionID]?.received[start] = request.body }
        let total = lock.withLock { uploads[sessionID]?.total ?? 0 }
        if Int64(end) >= total - 1 {
            let data = lock.withLock { () -> Data in
                let chunks = uploads[sessionID]?.received ?? [:]
                return chunks.keys.sorted().map { chunks[$0] ?? Data() }.reduce(Data(), +)
            }
            if let key = sessionKeys[sessionID] {
                lock.withLock {
                    if var existing = files[key] { existing.data = data; files[key] = existing }
                }
            }
            return .json(200, ["id": "done", "size": String(total)])
        }
        return StubResponse(status: 308, headers: ["Range": "bytes=0-\(end)"], body: Data())
    }

    func fileData(parentSuffix: String? = nil, name: String) -> Data? {
        lock.withLock { files.values.first { $0.name == name }?.data }
    }
    func fileCount() -> Int { lock.withLock { files.count } }
    func initiateCalls() -> Int { lock.withLock { initiateCount } }

    static func firstQuoted(in string: String) -> String? {
        quotedValue(in: string, after: "'")
    }
    static func quotedValue(in string: String, after marker: String) -> String? {
        guard let start = string.range(of: marker) else { return nil }
        let rest = string[start.upperBound...]
        guard let end = rest.firstIndex(of: "'") else { return nil }
        return String(rest[..<end])
    }
}
