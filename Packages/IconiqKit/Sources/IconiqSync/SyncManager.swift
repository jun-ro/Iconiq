import Foundation
import IconiqCore

/// Builds the destination for the current settings, or `nil` when not configured.
/// The app supplies one wired to `SecretStoring`; tests supply fakes.
public typealias SyncDestinationFactory = @Sendable (SyncSettings) -> (any SyncDestination)?

/// Folder sync: phone -> one destination, copies only.
///
/// - Uploads finished sessions only (`phase != .recording`).
/// - Each session is one folder (`<folderName>/<sessionFolder>/...`) whose name is fixed at first
///   sync, so renaming a lecture never moves its remote folder.
/// - A local manifest (`size` + SHA-256 per file, in `UserDefaults`) means only new/changed files
///   upload, and a failed run resumes from the files that already made it.
/// - `syncNow()` calls coalesce: one run at a time, concurrent callers await the same run.
/// - Nothing is ever deleted remotely; there is no delete code path at all.
public actor SyncManager: SyncManaging {
    private let sessionStore: any SessionStoring
    private let secrets: any SecretStoring
    private let defaults: UserDefaults
    private let network: any SyncNetworkMonitoring
    private let destinationFactory: SyncDestinationFactory
    private let now: @Sendable () -> Date
    private let exportsDirectory: URL
    private let googleAuth: GoogleAuth

    private var currentStatus: SyncStatus
    private var runningTask: Task<Void, Never>?
    private var statusContinuations: [UUID: AsyncStream<SyncStatus>.Continuation] = [:]

    private static let settingsKey = "sync.settings"
    private static let lastSyncKey = "sync.lastSync"
    private static let googleClientIDKey = "google.oauthClientID"

    /// - Parameter makeDestination: destination factory. When nil, a factory is built from
    ///   `secrets` + `googleAuth` (WebDAV password and Drive token read through `SecretStoring`).
    public init(sessionStore: any SessionStoring,
                secrets: any SecretStoring,
                defaults: UserDefaults = .standard,
                network: any SyncNetworkMonitoring = PathSyncNetworkMonitor(),
                makeDestination destinationFactory: SyncDestinationFactory? = nil,
                googleAuth: GoogleAuth? = nil,
                session: URLSession = .shared,
                now: @escaping @Sendable () -> Date = { Date.now },
                exportsDirectory: URL? = nil) {
        self.sessionStore = sessionStore
        self.secrets = secrets
        self.defaults = defaults
        self.network = network
        self.now = now
        self.exportsDirectory = exportsDirectory
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("IconiqSyncExports", isDirectory: true)
        let auth = googleAuth ?? GoogleAuth(secrets: secrets, session: session, now: now)
        if let savedClientID = defaults.string(forKey: Self.googleClientIDKey) {
            auth.setClientID(savedClientID)
        }
        self.googleAuth = auth

        if let destinationFactory {
            self.destinationFactory = destinationFactory
        } else {
            let secretStore = secrets
            self.destinationFactory = { settings in
                switch settings.kind {
                case .off:
                    return nil
                case .tailscale:
                    guard let url = settings.serverURL else { return nil }
                    return WebDAVDestination(baseURL: url, username: settings.username,
                                             passwordProvider: { (try? secretStore.read(SyncSupport.webDAVPasswordKey)) ?? nil })
                case .googleDrive:
                    return GoogleDriveDestination(tokenProvider: { force in
                        try await auth.accessToken(forceRefresh: force)
                    }, session: session, rootFolderName: settings.folderName)
                }
            }
        }

        let savedSettings = SyncManager.loadSettings(from: defaults)
        if savedSettings.kind == .off {
            self.currentStatus = .off
        } else if let last = defaults.object(forKey: Self.lastSyncKey) as? Date {
            self.currentStatus = .idle(lastSync: last)
        } else {
            self.currentStatus = .idle(lastSync: nil)
        }
    }

    // MARK: - Settings

    public func settings() async -> SyncSettings {
        Self.loadSettings(from: defaults)
    }

    public func save(_ settings: SyncSettings, password: String?) async throws {
        if settings.kind == .tailscale, let url = settings.serverURL, url.scheme?.lowercased() != "https" {
            throw SyncError.insecureAddress
        }
        let data = try JSONEncoder().encode(settings)
        defaults.set(data, forKey: Self.settingsKey)
        if let password {
            // Empty string clears the saved password; nil keeps it (documented contract).
            try secrets.write(password.isEmpty ? nil : password, for: SyncSupport.webDAVPasswordKey)
        }
        setStatus(settings.kind == .off ? .off : .idle(lastSync: lastSyncDate()))
    }

    public func disconnect() async throws {
        var settings = Self.loadSettings(from: defaults)
        settings.kind = .off
        try? defaults.set(JSONEncoder().encode(settings), forKey: Self.settingsKey)
        try secrets.write(nil, for: SyncSupport.webDAVPasswordKey)
        try googleAuth.signOut()
        setStatus(.off)
    }

    // MARK: - Google client ID (separate from SyncSettings, which is frozen)

    /// Stores the user's own iOS OAuth client ID. This is the only public way to supply it:
    /// `SyncSettings` has no field for it, and the client ID is not a secret, so it lives in
    /// `UserDefaults`, apart from the settings JSON.
    public func setGoogleClientID(_ clientID: String) async {
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(trimmed, forKey: Self.googleClientIDKey)
        googleAuth.setClientID(trimmed)
    }

    public func googleClientID() async -> String {
        googleAuth.clientID
    }

    public func connectGoogleDrive() async throws {
        guard !googleAuth.clientID.isEmpty else {
            throw SyncError.signInFailed("No Google client ID. Call setGoogleClientID(_:) with your own iOS OAuth client ID first.")
        }
        try await googleAuth.signIn()
        var settings = Self.loadSettings(from: defaults)
        settings.kind = .googleDrive
        try defaults.set(JSONEncoder().encode(settings), forKey: Self.settingsKey)
        setStatus(.idle(lastSync: lastSyncDate()))
    }

    // MARK: - Test / sync

    /// Uploads one tiny file to the sync folder and reports the true result: any failure
    /// (offline, 401, wrong host...) is thrown, never swallowed.
    public func test() async throws {
        let settings = Self.loadSettings(from: defaults)
        guard settings.kind != .off, let destination = destinationFactory(settings) else {
            throw SyncError.notConfigured
        }
        if settings.kind == .tailscale,
           let url = settings.serverURL, url.scheme?.lowercased() != "https" {
            throw SyncError.insecureAddress
        }
        try await destination.check()
        let probeDir = exportsDirectory.appendingPathComponent("probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: probeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: probeDir) }
        let file = probeDir.appendingPathComponent(".iconiq-sync-test.txt")
        try Data("Iconiq sync test \(now().timeIntervalSince1970)\n".utf8).write(to: file, options: [.atomic])
        let remotePath = "\(settings.folderName)/.iconiq-sync-test.txt"
        try await destination.upload(file, to: remotePath)
    }

    public func syncNow() async {
        if let runningTask {
            _ = await runningTask.value
            return
        }
        let task = Task { await self.performSync() }
        runningTask = task
        await task.value
        if runningTask == task { runningTask = nil }
    }

    public func statuses() async -> AsyncStream<SyncStatus> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<SyncStatus>.makeStream(of: SyncStatus.self)
        continuation.yield(currentStatus) // current status first, then every change
        statusContinuations[id] = continuation
        continuation.onTermination = { _ in
            Task { [weak self] in await self?.removeContinuation(id) }
        }
        return stream
    }

    public func isSynced(_ session: UUID) async -> Bool {
        let settings = Self.loadSettings(from: defaults)
        guard settings.kind != .off else { return false }
        do {
            let meta = try await sessionStore.load(session)
            guard meta.phase != .recording else { return false }
            let plan = try await buildPlan(for: meta, settings: settings)
            let manifest = loadManifest(sessionID: session, kind: settings.kind)
            guard let manifest else { return false }
            return plan.files.allSatisfy { file in
                manifest.entry(for: file.remotePath).map {
                    $0.sha256Hex == file.sha256Hex && $0.size == file.size
                } ?? false
            }
        } catch {
            return false
        }
    }

    // MARK: - Sync run

    private func performSync() async {
        let settings = Self.loadSettings(from: defaults)
        guard settings.kind != .off else {
            setStatus(.off)
            return
        }
        if settings.wifiOnly, await network.isOnWiFi() == false {
            setStatus(.waitingForWiFi)
            return
        }
        guard let destination = destinationFactory(settings) else {
            setStatus(.failed(.notConfigured))
            return
        }
        let metas: [SessionMeta]
        do {
            metas = try await sessionStore.list().filter { $0.phase != .recording }
        } catch {
            setStatus(.failed(SyncSupport.mapError(error)))
            return
        }
        do {
            try await destination.check()
        } catch let error as CancellationError {
            return
        } catch {
            setStatus(.failed(error as? SyncError ?? SyncSupport.mapError(error)))
            return
        }

        // Build the whole plan first (exports + hashes). Text/JSON first, stills, video last.
        var allFiles: [PlannedFile] = []
        var manifests: [UUID: SyncManifest] = [:]
        do {
            for meta in metas {
                let plan = try await buildPlan(for: meta, settings: settings)
                var manifest = loadManifest(sessionID: meta.id, kind: settings.kind)
                    ?? SyncManifest(folderName: plan.folderName)
                manifest.folderName = plan.folderName
                manifests[meta.id] = manifest
                let pending = plan.files.filter { file in
                    manifest.entry(for: file.remotePath).map {
                        $0.sha256Hex != file.sha256Hex || $0.size != file.size
                    } ?? true
                }
                allFiles.append(contentsOf: pending)
            }
        } catch {
            setStatus(.failed(SyncSupport.mapError(error)))
            return
        }

        var done = 0
        setStatus(.syncing(done: 0, total: allFiles.count))
        for file in allFiles {
            if Task.isCancelled { return }
            if settings.wifiOnly, await network.isOnWiFi() == false {
                setStatus(.waitingForWiFi)
                return
            }
            do {
                try await destination.upload(file.localURL, to: file.remotePath)
            } catch let error as CancellationError {
                return
            } catch {
                // Files already uploaded stay recorded in the manifest, so the next
                // syncNow() resumes with only what is left.
                setStatus(.failed(error as? SyncError ?? SyncSupport.mapError(error)))
                return
            }
            if var manifest = manifests[file.sessionID] {
                manifest.record(SyncManifestEntry(remotePath: file.remotePath,
                                                  size: file.size, sha256Hex: file.sha256Hex))
                manifests[file.sessionID] = manifest
                saveManifest(manifest, sessionID: file.sessionID, kind: settings.kind)
            }
            done += 1
            setStatus(.syncing(done: done, total: allFiles.count))
        }

        let finishedAt = now()
        defaults.set(finishedAt, forKey: Self.lastSyncKey)
        setStatus(.idle(lastSync: finishedAt))
    }

    // MARK: - Plan building

    private struct PlannedFile {
        var sessionID: UUID
        var localURL: URL
        var remotePath: String
        var size: Int64
        var sha256Hex: String
    }

    private struct SessionPlan {
        var folderName: String
        var files: [PlannedFile]
    }

    private func buildPlan(for meta: SessionMeta, settings: SyncSettings) async throws -> SessionPlan {
        let folderName = sessionFolderName(for: meta, kind: settings.kind)
        let base = "\(settings.folderName)/\(folderName)"
        let sessionDir = exportsDirectory.appendingPathComponent(meta.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)

        let segments = try await sessionStore.transcript(meta.id)
        let notes = try? await sessionStore.notes(meta.id)

        let transcriptURL = sessionDir.appendingPathComponent("transcript.txt")
        try SyncExportBuilder.transcriptText(segments: segments, speakers: meta.speakers)
            .write(to: transcriptURL, atomically: true, encoding: .utf8)

        let notesURL = sessionDir.appendingPathComponent("notes.md")
        try SyncExportBuilder.notesMarkdown(notes: notes, sessionTitle: meta.title)
            .write(to: notesURL, atomically: true, encoding: .utf8)

        let sessionURL = sessionDir.appendingPathComponent("session.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(meta).write(to: sessionURL, options: [.atomic])

        var files: [PlannedFile] = []
        func add(_ local: URL, _ remote: String) throws {
            let size = Int64((try? local.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            files.append(PlannedFile(sessionID: meta.id, localURL: local, remotePath: remote,
                                     size: size, sha256Hex: try SyncFileHash.sha256Hex(of: local)))
        }
        try add(transcriptURL, "\(base)/transcript.txt")
        try add(notesURL, "\(base)/notes.md")
        try add(sessionURL, "\(base)/session.json")

        let mediaDir = try await sessionStore.mediaDirectory(meta.id)
        let stillExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp", "gif"]
        let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
        if let enumerator = FileManager.default.enumerator(at: mediaDir, includingPropertiesForKeys: [.isRegularFileKey]) {
            var stills: [(URL, String)] = []
            var videos: [(URL, String)] = []
            for case let url as URL in enumerator {
                let ext = url.pathExtension.lowercased()
                let relative = url.path.replacingOccurrences(of: mediaDir.path.hasSuffix("/") ? mediaDir.path : mediaDir.path + "/", with: "")
                if "media/\(relative)".contains("..") { continue }
                if stillExtensions.contains(ext) {
                    stills.append((url, "media/\(relative)"))
                } else if settings.includeVideos, videoExtensions.contains(ext) {
                    videos.append((url, "media/\(relative)"))
                }
            }
            stills.sort { $0.1 < $1.1 }
            videos.sort { $0.1 < $1.1 }
            for (url, relative) in stills { try add(url, "\(base)/\(relative)") }
            for (url, relative) in videos { try add(url, "\(base)/\(relative)") }
        }
        return SessionPlan(folderName: folderName, files: files)
    }

    /// The remote folder name is fixed the first time a session syncs (persisted), so a later
    /// rename keeps uploading into the same folder.
    private func sessionFolderName(for meta: SessionMeta, kind: SyncKind) -> String {
        let key = "sync.folder.\(kind.rawValue).\(meta.id.uuidString)"
        if let saved = defaults.string(forKey: key), !saved.isEmpty {
            return saved
        }
        if let manifest = loadManifest(sessionID: meta.id, kind: kind) {
            defaults.set(manifest.folderName, forKey: key)
            return manifest.folderName
        }
        let name = SyncExportBuilder.sessionFolderName(title: meta.title, createdAt: meta.createdAt, id: meta.id)
        defaults.set(name, forKey: key)
        return name
    }

    // MARK: - Persistence

    private static func loadSettings(from defaults: UserDefaults) -> SyncSettings {
        guard let data = defaults.data(forKey: settingsKey),
              let settings = try? JSONDecoder().decode(SyncSettings.self, from: data) else {
            return SyncSettings()
        }
        return settings
    }

    private func manifestKey(sessionID: UUID, kind: SyncKind) -> String {
        "sync.manifest.\(kind.rawValue).\(sessionID.uuidString)"
    }

    private func loadManifest(sessionID: UUID, kind: SyncKind) -> SyncManifest? {
        guard let data = defaults.data(forKey: manifestKey(sessionID: sessionID, kind: kind)) else { return nil }
        return try? JSONDecoder().decode(SyncManifest.self, from: data)
    }

    private func saveManifest(_ manifest: SyncManifest, sessionID: UUID, kind: SyncKind) {
        if let data = try? JSONEncoder().encode(manifest) {
            defaults.set(data, forKey: manifestKey(sessionID: sessionID, kind: kind))
        }
    }

    private func lastSyncDate() -> Date? {
        defaults.object(forKey: Self.lastSyncKey) as? Date
    }

    // MARK: - Status stream

    private func setStatus(_ status: SyncStatus) {
        currentStatus = status
        for continuation in statusContinuations.values {
            continuation.yield(status)
        }
    }

    private func removeContinuation(_ id: UUID) {
        statusContinuations[id] = nil
    }
}
