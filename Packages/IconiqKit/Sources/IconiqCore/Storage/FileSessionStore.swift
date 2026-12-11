import Foundation

public enum FileSessionStoreError: Error, Equatable, Sendable {
    case sessionNotFound(UUID)
    case corruptSession(UUID)
    case corruptVoicesFile
}

/// Plain-file session storage: one folder per session under `root`
/// (`<uuid>/session.json`, `transcript.jsonl`, `notes.json`, `plan.json`,
/// `media/`), plus `voices.json` beside `root`.
///
/// Transcript appends are the crash-critical path: each append repairs a
/// torn final line (no trailing newline and undecodable) by truncating it
/// before writing, then fsyncs. A torn line that happens to decode is kept
/// and terminated with a newline. Reads skip undecodable lines and apply
/// last-line-per-id wins.
///
/// Writes ignore task cancellation, so stopping a session cannot drop its last words.
public actor FileSessionStore: SessionStoring {
    public nonisolated let root: URL
    public nonisolated let voicesURL: URL

    public init(root: URL) {
        self.root = root
        self.voicesURL = root.deletingLastPathComponent().appendingPathComponent("voices.json")
    }

    /// `Application Support/Sessions`, falling back to a temporary
    /// directory if Application Support is somehow unavailable.
    public nonisolated static var defaultRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Sessions", isDirectory: true)
    }

    public nonisolated static var defaultVoicesURL: URL {
        defaultRoot.deletingLastPathComponent().appendingPathComponent("voices.json")
    }

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Lossless for fractional seconds, unlike ISO8601 at second precision.
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    // MARK: - Sessions

    public func list() async throws -> [SessionMeta] {
        try Task.checkCancellation()
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        let entries = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        var metas: [SessionMeta] = []
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            let metaFile = entry.appendingPathComponent("session.json")
            // One corrupt session must not hide the others.
            if let data = try? Data(contentsOf: metaFile),
               let meta = try? decoder.decode(SessionMeta.self, from: data) {
                metas.append(meta)
            } else if let meta = recoveredMeta(in: entry) {
                metas.append(meta)
            }
        }
        return metas.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.uuidString > rhs.id.uuidString
        }
    }

    public func load(_ id: UUID) async throws -> SessionMeta {
        try Task.checkCancellation()
        let dir = sessionDirectory(id)
        let url = dir.appendingPathComponent("session.json")
        if let data = try? Data(contentsOf: url),
           let meta = try? decoder.decode(SessionMeta.self, from: data) {
            return meta
        }
        if let meta = recoveredMeta(in: dir) { return meta }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw FileSessionStoreError.sessionNotFound(id)
        }
        throw FileSessionStoreError.corruptSession(id)
    }

    public func save(_ meta: SessionMeta) async throws {
        let dir = sessionDirectory(meta.id)
        try ensureDirectory(dir)
        try atomicWrite(encoder.encode(meta), to: dir.appendingPathComponent("session.json"))
    }

    /// Idempotent: deleting a missing session is a no-op.
    public func delete(_ id: UUID) async throws {
        let dir = sessionDirectory(id)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: - Transcript

    public func append(_ segments: [TranscriptSegment], to id: UUID) async throws {
        let dir = sessionDirectory(id)
        try ensureDirectory(dir)
        let file = dir.appendingPathComponent("transcript.jsonl")
        let fm = FileManager.default

        var prefix = Data()
        if !fm.fileExists(atPath: file.path) {
            try atomicWrite(Data(), to: file)
        } else {
            prefix = try repairTail(of: file)
        }

        guard !segments.isEmpty else { return }
        var payload = prefix
        for segment in segments {
            payload.append(try encoder.encode(segment))
            payload.append(0x0A)
        }
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        try handle.write(contentsOf: payload)
        try handle.synchronize()
    }

    public func transcript(_ id: UUID) async throws -> [TranscriptSegment] {
        try Task.checkCancellation()
        let dir = sessionDirectory(id)
        guard FileManager.default.fileExists(atPath: dir.path) else {
            throw FileSessionStoreError.sessionNotFound(id)
        }
        let file = dir.appendingPathComponent("transcript.jsonl")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try readTranscript(file)
    }

    // MARK: - Notes / plan

    public func notes(_ id: UUID) async throws -> LectureNotes? {
        try Task.checkCancellation()
        let url = sessionDirectory(id).appendingPathComponent("notes.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try decoder.decode(LectureNotes.self, from: Data(contentsOf: url))
        } catch {
            throw FileSessionStoreError.corruptSession(id)
        }
    }

    public func save(_ notes: LectureNotes, for id: UUID) async throws {
        let dir = sessionDirectory(id)
        try ensureDirectory(dir)
        try atomicWrite(encoder.encode(notes), to: dir.appendingPathComponent("notes.json"))
    }

    public func plan(_ id: UUID) async throws -> ScenePlan? {
        try Task.checkCancellation()
        let url = sessionDirectory(id).appendingPathComponent("plan.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try decoder.decode(ScenePlan.self, from: Data(contentsOf: url))
        } catch {
            throw FileSessionStoreError.corruptSession(id)
        }
    }

    public func save(_ plan: ScenePlan, for id: UUID) async throws {
        let dir = sessionDirectory(id)
        try ensureDirectory(dir)
        try atomicWrite(encoder.encode(plan), to: dir.appendingPathComponent("plan.json"))
    }

    // MARK: - Media / voices

    public func mediaDirectory(_ id: UUID) async throws -> URL {
        try Task.checkCancellation()
        let dir = sessionDirectory(id).appendingPathComponent("media", isDirectory: true)
        try ensureDirectory(dir)
        return dir
    }

    public func voices() async throws -> [VoiceProfile] {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: voicesURL.path) else { return [] }
        do {
            return try decoder.decode([VoiceProfile].self, from: Data(contentsOf: voicesURL))
        } catch {
            throw FileSessionStoreError.corruptVoicesFile
        }
    }

    public func save(_ voices: [VoiceProfile]) async throws {
        try ensureDirectory(voicesURL.deletingLastPathComponent())
        try atomicWrite(encoder.encode(voices), to: voicesURL)
    }

    // MARK: - Helpers

    /// Returns bytes to write before the next line. Reads only the last byte unless the final line is torn,
    /// because this runs every few seconds on a file that grows all lecture.
    private func repairTail(of file: URL) throws -> Data {
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size > 0 else { return Data() }
        try handle.seek(toOffset: size - 1)
        if try handle.read(upToCount: 1)?.first == 0x0A { return Data() }

        let existing = try Data(contentsOf: file)
        let tornStart = existing.lastIndex(of: 0x0A).map { existing.index(after: $0) } ?? existing.startIndex
        if (try? decoder.decode(TranscriptSegment.self, from: Data(existing[tornStart...]))) != nil {
            return Data([0x0A]) // Fully written, only the newline was lost.
        }
        try handle.truncate(atOffset: UInt64(tornStart))
        return Data()
    }

    /// `session.json` is missing or damaged but the transcript survived: keep the lecture reachable.
    private func recoveredMeta(in directory: URL) -> SessionMeta? {
        guard let id = UUID(uuidString: directory.lastPathComponent) else { return nil }
        let file = directory.appendingPathComponent("transcript.jsonl")
        guard let segments = try? readTranscript(file), let last = segments.last else { return nil }
        let created = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate
        return SessionMeta(
            id: id, title: "Recovered lecture", createdAt: created ?? .distantPast,
            duration: last.end, phase: .needsNotes, engine: .nemotron
        )
    }

    private func readTranscript(_ file: URL) throws -> [TranscriptSegment] {
        var byID: [Int: TranscriptSegment] = [:]
        for line in try Data(contentsOf: file).split(separator: 0x0A, omittingEmptySubsequences: true) {
            // Undecodable lines (torn tail, corruption) are skipped.
            if let segment = try? decoder.decode(TranscriptSegment.self, from: Data(line)) {
                byID[segment.id] = segment // Last line per id wins.
            }
        }
        // Reading order. Text recovered from the safety audio gets a later id
        // than the live text after it, and ids must not change once notes cite them.
        return byID.values.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    private func sessionDirectory(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func ensureDirectory(_ url: URL) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue { return }
        try fm.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        applyProtection(to: url)
    }

    private func atomicWrite(_ data: Data, to url: URL) throws {
        try ensureDirectory(url.deletingLastPathComponent())
        try data.write(
            to: url,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        applyProtection(to: url)
    }

    /// Best effort: file protection is enforced by iOS; on macOS (CI) the
    /// attribute is accepted/ignored and setting it may be a no-op.
    private func applyProtection(to url: URL) {
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }
}
