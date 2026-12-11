import Foundation
import IconiqCore

/// Refuses redirects to a different host. A same-host redirect is followed (some servers
/// canonicalise a trailing slash); anything else is refused and the 3xx surfaces as an error.
public final class WebDAVRedirectDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    public override init() { super.init() }

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest,
                           completionHandler: @escaping (URLRequest?) -> Void) {
        let originalHost = task.originalRequest?.url?.host()
        let newHost = request.url?.host()
        if let originalHost, let newHost, originalHost.caseInsensitiveCompare(newHost) == .orderedSame {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

/// WebDAV over HTTPS (Tailscale Serve in front of `rclone serve webdav` on the user's computer).
///
/// Uploads stream from the local file to a temporary remote name, then `MOVE` it over the old
/// copy. A failed or interrupted upload therefore never damages the copy that is already there.
/// There is deliberately no DELETE anywhere in this type.
public final class WebDAVDestination: SyncDestination, @unchecked Sendable {
    public let baseURL: URL
    public let username: String
    private let passwordProvider: @Sendable () -> String?
    private let session: URLSession
    private let lock = NSLock()
    private var knownCollections: Set<String> = []

    /// - Parameters:
    ///   - password: the WebDAV password (the app reads it from `SecretStoring`; never persist it here).
    ///   - session: inject a stubbed session in tests. The default session uses
    ///     `WebDAVRedirectDelegate` so redirects to another host are refused.
    public init(baseURL: URL, username: String, password: String?,
                session: URLSession = WebDAVDestination.makeDefaultSession()) {
        self.baseURL = baseURL
        self.username = username
        self.passwordProvider = { password }
        self.session = session
    }

    /// Password supplied lazily so the composition root can read it from `SecretStoring` per request.
    public init(baseURL: URL, username: String,
                passwordProvider: @escaping @Sendable () -> String?,
                session: URLSession = WebDAVDestination.makeDefaultSession()) {
        self.baseURL = baseURL
        self.username = username
        self.passwordProvider = passwordProvider
        self.session = session
    }

    public static func makeDefaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        return URLSession(configuration: configuration, delegate: WebDAVRedirectDelegate(), delegateQueue: nil)
    }

    private func requireHTTPS() throws {
        guard baseURL.scheme?.lowercased() == "https" else { throw SyncError.insecureAddress }
    }

    private func authorizedRequest(url: URL, method: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        let password = passwordProvider() ?? ""
        let credential = Data("\(username):\(password)".utf8).base64EncodedString()
        request.setValue("Basic \(credential)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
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

    /// Reachability + credentials. `PROPFIND Depth: 0` on the base URL.
    public func check() async throws {
        try requireHTTPS()
        guard let url = SyncSupport.url(base: baseURL, relativePath: "") else {
            throw SyncError.insecureAddress
        }
        var request = authorizedRequest(url: url, method: "PROPFIND")
        request.setValue("0", forHTTPHeaderField: "Depth")
        let (body, http) = try await data(for: request)
        if let error = SyncSupport.syncError(status: http.statusCode,
                                             body: String(data: body, encoding: .utf8),
                                             ok: 200...299) {
            throw error
        }
        // PROPFIND success is 207; any 2xx from a WebDAV server is accepted above.
    }

    /// Creates each missing collection on the way to `remotePath` (`MKCOL` per missing folder).
    private func ensureCollections(for remotePath: String) async throws {
        let components = remotePath.split(separator: "/", omittingEmptySubsequences: true)
        guard components.count > 1 else { return }
        var prefix: [String] = []
        for component in components.dropLast() {
            prefix.append(String(component))
            let path = prefix.joined(separator: "/")
            let alreadyKnown = lock.withLock { knownCollections.contains(path) }
            if alreadyKnown { continue }
            guard let url = SyncSupport.url(base: baseURL, relativePath: path) else {
                throw SyncError.server(status: 0)
            }
            let request = authorizedRequest(url: url, method: "MKCOL")
            let (body, http) = try await data(for: request)
            // 201 created, 405 already exists (rclone), 200/204 some servers.
            if let error = SyncSupport.syncError(status: http.statusCode,
                                                 body: String(data: body, encoding: .utf8),
                                                 ok: 200...299) {
                if http.statusCode == 405 {
                    lock.withLock { knownCollections.insert(path) }
                    continue
                }
                throw error
            }
            lock.withLock { knownCollections.insert(path) }
        }
    }

    /// Atomic replace: stream `PUT` to `<remotePath>.part-<uuid>`, then `MOVE` it over the target.
    public func upload(_ file: URL, to remotePath: String) async throws {
        try requireHTTPS()
        if Task.isCancelled { throw CancellationError() }
        try await ensureCollections(for: remotePath)

        let tempPath = remotePath + ".part-" + UUID().uuidString
        guard let tempURL = SyncSupport.url(base: baseURL, relativePath: tempPath),
              let finalURL = SyncSupport.url(base: baseURL, relativePath: remotePath) else {
            throw SyncError.server(status: 0)
        }

        var put = authorizedRequest(url: tempURL, method: "PUT")
        put.setValue(SyncSupport.mimeType(for: remotePath), forHTTPHeaderField: "Content-Type")
        let putResponse: URLResponse
        do {
            (_, putResponse) = try await session.upload(for: put, fromFile: file)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw SyncSupport.mapError(error)
        }
        guard let putHTTP = putResponse as? HTTPURLResponse else { throw SyncError.server(status: 0) }
        if let error = SyncSupport.syncError(status: putHTTP.statusCode, ok: 200...299) {
            throw error
        }
        if Task.isCancelled { throw CancellationError() }

        var move = authorizedRequest(url: tempURL, method: "MOVE")
        move.setValue(finalURL.absoluteString, forHTTPHeaderField: "Destination")
        move.setValue("T", forHTTPHeaderField: "Overwrite")
        let (body, http) = try await data(for: move)
        if let error = SyncSupport.syncError(status: http.statusCode,
                                             body: String(data: body, encoding: .utf8),
                                             ok: 200...299) {
            throw error
        }
    }
}
