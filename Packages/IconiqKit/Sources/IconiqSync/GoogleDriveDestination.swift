import Foundation
import IconiqCore

/// Google Drive destination (OAuth `drive.file` only).
///
/// Folders are found or created by app properties (`iconiqRoot` / `iconiqSessionFolder`), so a
/// re-sync never creates duplicates. Uploads are resumable: initiate, then `PUT` file chunks
/// (256 KiB multiples in production size terms; the chunk size is injectable for tests) to the
/// session URI. An existing file is updated in place with `PATCH`, keeping its file ID.
/// There is deliberately no DELETE anywhere in this type.
public actor GoogleDriveDestination: SyncDestination {
    public typealias TokenProvider = @Sendable (_ forceRefresh: Bool) async throws -> String

    private let tokenProvider: TokenProvider
    private let session: URLSession
    private let rootFolderName: String
    private let chunkSize: Int
    private var folderIDs: [String: String] = [:] // app-property key or path -> folder id

    public init(tokenProvider: @escaping TokenProvider,
                session: URLSession = .shared,
                rootFolderName: String = "Iconiq",
                chunkSize: Int = 8 * 1024 * 1024) {
        self.tokenProvider = tokenProvider
        self.session = session
        self.rootFolderName = rootFolderName
        self.chunkSize = max(1, chunkSize)
    }

    // MARK: - SyncDestination

    public func check() async throws {
        _ = try await rootFolderID()
    }

    public func upload(_ file: URL, to remotePath: String) async throws {
        if Task.isCancelled { throw CancellationError() }
        var components = remotePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        // The manager prefixes the root folder name (e.g. "Iconiq/..."); Drive resolves it
        // itself by app property, so drop a matching first component.
        if let first = components.first, first == rootFolderName {
            components.removeFirst()
        }
        guard !components.isEmpty else { throw SyncError.server(status: 0) }
        let fileName = components.last ?? ""
        let parentFolderName = components.dropLast().joined(separator: "/")
        let parentID = try await folderID(forPath: parentFolderName)
        let sha = try SyncFileHash.sha256Hex(of: file)
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let existingID = try await findFile(name: fileName, in: parentID)

        // Initiate the resumable upload. A 401 gets exactly one retry with a refreshed token.
        var token = try await tokenProvider(false)
        let uploadURI: URL
        do {
            uploadURI = try await initiate(fileName: fileName, parentID: parentID,
                                           existingID: existingID, size: Int64(size), sha256: sha,
                                           remotePath: remotePath, token: token)
        } catch SyncError.unauthorized {
            token = try await tokenProvider(true)
            uploadURI = try await initiate(fileName: fileName, parentID: parentID,
                                           existingID: existingID, size: Int64(size), sha256: sha,
                                           remotePath: remotePath, token: token)
        }
        try await sendChunks(uploadURI: uploadURI, file: file, total: Int64(size), token: token)
    }

    // MARK: - Folders by app properties

    private func rootFolderID() async throws -> String {
        if let cached = folderIDs["__root__"] { return cached }
        if let found = try await findFolder(query: "appProperties has {key='iconiqRoot' and value='true'}") {
            folderIDs["__root__"] = found
            return found
        }
        let id = try await createFolder(name: rootFolderName,
                                        properties: ["iconiqRoot": "true"], parentID: nil)
        folderIDs["__root__"] = id
        return id
    }

    private func folderID(forPath path: String) async throws -> String {
        let root = try await rootFolderID()
        if path.isEmpty { return root }
        if let cached = folderIDs[path] { return cached }
        var parentID = root
        var current = ""
        for component in path.split(separator: "/") {
            current = current.isEmpty ? String(component) : current + "/" + component
            if let cached = folderIDs[current] {
                parentID = cached
                continue
            }
            let key = "iconiqFolder"
            let value = current
            if let found = try await findFolder(query: "appProperties has {key='\(key)' and value='\(Self.escapeQuery(value))'} and '\(parentID)' in parents") {
                folderIDs[current] = found
                parentID = found
            } else {
                let id = try await createFolder(name: String(component),
                                                properties: [key: value], parentID: parentID)
                folderIDs[current] = id
                parentID = id
            }
        }
        return parentID
    }

    private static func escapeQuery(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }

    private func findFolder(query: String) async throws -> String? {
        let files = try await listFiles(query: query)
        return files.first?.id
    }

    private func findFile(name: String, in parentID: String) async throws -> String? {
        let query = "'\(parentID)' in parents and name='\(Self.escapeQuery(name))' and trashed=false"
        return try await listFiles(query: query).first?.id
    }

    private func listFiles(query: String) async throws -> [DriveFile] {
        var all: [DriveFile] = []
        var pageToken: String?
        repeat {
            var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            var items = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "spaces", value: "drive"),
                URLQueryItem(name: "pageSize", value: "1000"),
                URLQueryItem(name: "fields", value: "files(id,name,mimeType,size),nextPageToken"),
            ]
            if let pageToken { items.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            components.queryItems = items
            guard let url = components.url else { throw SyncError.server(status: 0) }
            let (data, http) = try await authorizedData(url: url, method: "GET")
            if let error = Self.driveError(status: http.statusCode, body: String(data: data, encoding: .utf8)) {
                throw error
            }
            let page = try JSONDecoder().decode(DriveFileList.self, from: data)
            all.append(contentsOf: page.files ?? [])
            pageToken = page.nextPageToken
        } while pageToken != nil
        return all
    }

    private func createFolder(name: String, properties: [String: String], parentID: String?) async throws -> String {
        guard let url = URL(string: "https://www.googleapis.com/drive/v3/files?fields=id") else {
            throw SyncError.server(status: 0)
        }
        var body: [String: Any] = [
            "name": name,
            "mimeType": "application/vnd.google-apps.folder",
            "appProperties": properties,
        ]
        if let parentID { body["parents"] = [parentID] }
        let (data, http) = try await authorizedData(url: url, method: "POST", jsonBody: body)
        if let error = Self.driveError(status: http.statusCode, body: String(data: data, encoding: .utf8)) {
            throw error
        }
        let created = try JSONDecoder().decode(DriveFile.self, from: data)
        guard let id = created.id else { throw SyncError.server(status: http.statusCode) }
        return id
    }

    // MARK: - Resumable upload

    private func initiate(fileName: String, parentID: String, existingID: String?,
                          size: Int64, sha256: String, remotePath: String, token: String) async throws -> URL {
        let endpoint: URL?
        if let existingID {
            endpoint = URL(string: "https://www.googleapis.com/upload/drive/v3/files/\(existingID)?uploadType=resumable&fields=id,size")
        } else {
            endpoint = URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id,size")
        }
        guard let endpoint else { throw SyncError.server(status: 0) }
        var metadata: [String: Any] = [
            "name": fileName,
            "appProperties": ["iconiqPath": remotePath, "iconiqSha256": sha256],
        ]
        if existingID == nil { metadata["parents"] = [parentID] }
        var request = URLRequest(url: endpoint)
        request.httpMethod = existingID == nil ? "POST" : "PATCH"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue(SyncSupport.mimeType(for: fileName), forHTTPHeaderField: "X-Upload-Content-Type")
        request.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
        request.httpBody = try JSONSerialization.data(withJSONObject: metadata)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw SyncSupport.mapError(error)
        }
        guard let http = response as? HTTPURLResponse else { throw SyncError.server(status: 0) }
        if let error = Self.driveError(status: http.statusCode, body: String(data: data, encoding: .utf8)) {
            throw error
        }
        guard let location = http.value(forHTTPHeaderField: "Location"),
              let uri = URL(string: location) else {
            throw SyncError.server(status: http.statusCode)
        }
        return uri
    }

    private func sendChunks(uploadURI: URL, file: URL, total: Int64, token: String) async throws {
        if total == 0 {
            var request = URLRequest(url: uploadURI)
            request.httpMethod = "PUT"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("0", forHTTPHeaderField: "Content-Length")
            let (data, response) = try await dataOrThrow(request)
            let http = response
            if let error = Self.driveError(status: http.statusCode, body: String(data: data, encoding: .utf8)) {
                throw error
            }
            return
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var offset: Int64 = 0
        var resumeAttempts = 0
        while offset < total {
            if Task.isCancelled { throw CancellationError() }
            let length = min(Int64(chunkSize), total - offset)
            try handle.seek(toFileOffset: UInt64(offset))
            let chunk = try handle.read(upToCount: Int(length)) ?? Data()
            var request = URLRequest(url: uploadURI)
            request.httpMethod = "PUT"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("bytes \(offset)-\(offset + Int64(chunk.count) - 1)/\(total)",
                             forHTTPHeaderField: "Content-Range")
            request.httpBody = chunk
            let (data, http): (Data, HTTPURLResponse)
            do {
                (data, http) = try await dataOrThrow(request)
            } catch let error as CancellationError {
                throw error
            } catch {
                // Interrupted mid-chunk: ask the server where it got to, once per chunk.
                if resumeAttempts >= 2 { throw SyncSupport.mapError(error) }
                resumeAttempts += 1
                offset = try await resumeOffset(uploadURI: uploadURI, total: total, token: token) ?? offset
                continue
            }
            switch http.statusCode {
            case 200, 201:
                if offset + Int64(chunk.count) >= total { return }
                offset += Int64(chunk.count)
            case 308:
                if let range = http.value(forHTTPHeaderField: "Range"), let resume = Self.parseRangeEnd(range) {
                    offset = resume + 1
                } else {
                    offset += Int64(chunk.count)
                }
                if offset >= total { return }
            default:
                if let error = Self.driveError(status: http.statusCode, body: String(data: data, encoding: .utf8)) {
                    throw error
                }
            }
        }
    }

    /// Status query: empty PUT with `Content-Range: bytes */total`. Returns the next byte to send.
    private func resumeOffset(uploadURI: URL, total: Int64, token: String) async throws -> Int64? {
        var request = URLRequest(url: uploadURI)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("bytes */\(total)", forHTTPHeaderField: "Content-Range")
        request.setValue("0", forHTTPHeaderField: "Content-Length")
        let (_, http) = try await dataOrThrow(request)
        switch http.statusCode {
        case 308:
            if let range = http.value(forHTTPHeaderField: "Range") {
                return Self.parseRangeEnd(range).map { $0 + 1 }
            }
            return 0
        case 404:
            return 0 // session gone: restart the file from byte 0
        case 200, 201:
            return total // already complete
        default:
            return nil
        }
    }

    static func parseRangeEnd(_ range: String) -> Int64? {
        // `bytes=0-4194303`
        guard let dash = range.lastIndex(of: "-") else { return nil }
        return Int64(range[range.index(after: dash)...])
    }

    // MARK: - HTTP helpers

    private func authorizedData(url: URL, method: String, jsonBody: [String: Any]? = nil) async throws -> (Data, HTTPURLResponse) {
        var token = try await tokenProvider(false)
        do {
            let result = try await perform(url: url, method: method, jsonBody: jsonBody, token: token)
            if let error = Self.driveError(status: result.1.statusCode,
                                           body: String(data: result.0, encoding: .utf8)) {
                throw error
            }
            return result
        } catch SyncError.unauthorized {
            token = try await tokenProvider(true)
            let result = try await perform(url: url, method: method, jsonBody: jsonBody, token: token)
            if let error = Self.driveError(status: result.1.statusCode,
                                           body: String(data: result.0, encoding: .utf8)) {
                throw error
            }
            return result
        }
    }

    private func perform(url: URL, method: String, jsonBody: [String: Any]?, token: String) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let jsonBody {
            request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }
        return try await dataOrThrow(request)
    }

    private func dataOrThrow(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw SyncError.server(status: 0) }
            return (data, http)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw SyncSupport.mapError(error)
        }
    }

    /// Quota/auth mapping. Rate limiting is retryable (`server`), exhausted storage quota maps to
    /// `storageFull`, and a 401 that survives a token refresh is `unauthorized`.
    static func driveError(status: Int, body: String?) -> SyncError? {
        if (200...299).contains(status) || status == 308 { return nil }
        let text = (body ?? "").lowercased()
        if status == 401 { return .unauthorized }
        if status == 403 || status == 429 {
            if text.contains("quotaexceeded") || text.contains("storagequota") || text.contains("quota exceeded") {
                return .storageFull
            }
            if text.contains("limitexceeded") || text.contains("ratelimit") || text.contains("userratelimit") {
                return .server(status: status)
            }
            if status == 403 { return .unauthorized }
            return .server(status: status)
        }
        if status == 507 { return .storageFull }
        return .server(status: status)
    }
}

struct DriveFile: Decodable {
    var id: String?
    var name: String?
    var mimeType: String?
    var size: String?
}

struct DriveFileList: Decodable {
    var files: [DriveFile]?
    var nextPageToken: String?
}
