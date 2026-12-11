import Foundation

public enum SyncKind: String, Codable, CaseIterable, Sendable {
    case off
    /// WebDAV over HTTPS on the user's own computer, reached through Tailscale.
    case tailscale
    case googleDrive
}

public struct SyncSettings: Codable, Hashable, Sendable {
    public var kind: SyncKind
    /// WebDAV address. Must be HTTPS.
    public var serverURL: URL?
    public var username: String
    public var folderName: String
    public var wifiOnly: Bool
    public var includeVideos: Bool

    public init(
        kind: SyncKind = .off, serverURL: URL? = nil, username: String = "",
        folderName: String = "Iconiq", wifiOnly: Bool = true, includeVideos: Bool = true
    ) {
        self.kind = kind
        self.serverURL = serverURL
        self.username = username
        self.folderName = folderName
        self.wifiOnly = wifiOnly
        self.includeVideos = includeVideos
    }
}

public enum SyncError: Error, Equatable, Sendable {
    case notConfigured
    case insecureAddress
    case unauthorized
    /// The computer is off, asleep or not on the Tailscale network.
    case unreachable
    case storageFull
    case server(status: Int)
    case signInFailed(String)
}

public enum SyncStatus: Equatable, Sendable {
    case off
    case idle(lastSync: Date?)
    case syncing(done: Int, total: Int)
    case waitingForWiFi
    case failed(SyncError)
}

/// One place files can go. Copies only. There is no delete on purpose.
public protocol SyncDestination: Sendable {
    func check() async throws
    /// `remotePath` is relative to the sync folder and uses `/`. Replaces an older copy. A failed upload
    /// must not damage the copy that is already there.
    func upload(_ file: URL, to remotePath: String) async throws
}

public protocol SyncManaging: Sendable {
    func settings() async -> SyncSettings
    /// `password == nil` keeps the saved one.
    func save(_ settings: SyncSettings, password: String?) async throws
    func connectGoogleDrive() async throws
    func disconnect() async throws
    func test() async throws
    /// Uploads new and changed files of every finished session. Safe to call often.
    func syncNow() async
    /// Emits the current status first, then every change.
    func statuses() async -> AsyncStream<SyncStatus>
    func isSynced(_ session: UUID) async -> Bool
    /// The user's own iOS OAuth client ID for Google Drive. Empty when not set.
    func googleClientID() async -> String
    func setGoogleClientID(_ clientID: String) async
}

public extension SyncManaging {
    func googleClientID() async -> String { "" }
    func setGoogleClientID(_ clientID: String) async {}
}
