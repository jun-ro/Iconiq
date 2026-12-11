import CryptoKit
import Foundation
import IconiqCore

/// Shared helpers for sync destinations and the manager.
public enum SyncSupport {
    /// Secret names. Passwords and tokens live only behind `SecretStoring` (Keychain in the app).
    public static let webDAVPasswordKey = "sync.webdav.password"
    public static let googleRefreshTokenKey = "google.refreshToken"

    /// Percent-encodes one path component. Only RFC 3986 unreserved characters pass through, so
    /// spaces, `#`, `?` and non-ASCII can never corrupt the URL structure.
    public static func encodePathComponent(_ component: String) -> String {
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return component.addingPercentEncoding(withAllowedCharacters: allowed) ?? component
    }

    /// Joins a base URL and relative path segments with correct encoding.
    public static func url(base: URL, relativePath: String) -> URL? {
        let baseString = base.absoluteString.hasSuffix("/") ? String(base.absoluteString.dropLast()) : base.absoluteString
        let encoded = relativePath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { encodePathComponent(String($0)) }
            .joined(separator: "/")
        return URL(string: encoded.isEmpty ? baseString : baseString + "/" + encoded)
    }

    /// Maps a URLSession/URLError to a `SyncError`. Cancellation is rethrown by callers before this.
    public static func mapError(_ error: Error) -> SyncError {
        if let syncError = error as? SyncError { return syncError }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                 .internationalRoamingOff, .callIsActive, .dataNotAllowed:
                return .unreachable
            case .badServerResponse, .cannotDecodeContentData:
                return .server(status: urlError.code.rawValue)
            default:
                return .unreachable
            }
        }
        return .server(status: 0)
    }

    /// Maps an HTTP status (and optional body text) to a `SyncError`, or nil when `ok` includes it.
    public static func syncError(status: Int, body: String? = nil, ok: ClosedRange<Int>) -> SyncError? {
        if ok.contains(status) { return nil }
        let text = (body ?? "").lowercased()
        switch status {
        case 401, 403:
            if text.contains("quota") && text.contains("exceeded") && status == 403 {
                // Drive storage quota. Rate limits below are 429 / userRateLimitExceeded.
                if text.contains("storagelimit") || text.contains("storage quota") || text.contains("quotaexceeded") {
                    return .storageFull
                }
            }
            if text.contains("userratelimitexceeded") || text.contains("ratelimit") {
                return .server(status: status)
            }
            return .unauthorized
        case 507:
            return .storageFull
        default:
            return .server(status: status)
        }
    }

    public static func mimeType(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "txt": return "text/plain"
        case "md": return "text/markdown"
        case "json": return "application/json"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "m4v": return "video/x-m4v"
        default: return "application/octet-stream"
        }
    }
}

/// Streaming SHA-256 (bounded memory) for local manifest entries.
public enum SyncFileHash {
    public static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// One uploaded file's identity in the local manifest.
public struct SyncManifestEntry: Codable, Equatable, Sendable {
    public var remotePath: String
    public var size: Int64
    public var sha256Hex: String
    public init(remotePath: String, size: Int64, sha256Hex: String) {
        self.remotePath = remotePath
        self.size = size
        self.sha256Hex = sha256Hex
    }
}

/// Per-session manifest persisted on the phone. Remote copies are never deleted to match it.
public struct SyncManifest: Codable, Equatable, Sendable {
    public var folderName: String
    public var files: [SyncManifestEntry]
    public init(folderName: String, files: [SyncManifestEntry] = []) {
        self.folderName = folderName
        self.files = files
    }
    func entry(for remotePath: String) -> SyncManifestEntry? {
        files.first { $0.remotePath == remotePath }
    }
    mutating func record(_ entry: SyncManifestEntry) {
        files.removeAll { $0.remotePath == entry.remotePath }
        files.append(entry)
        files.sort { $0.remotePath < $1.remotePath }
    }
}

/// Builds the readable exports a session syncs next to the raw `session.json`.
public enum SyncExportBuilder {
    public static func speakerName(for label: SpeakerLabel, speakers: [SessionSpeaker]) -> String {
        switch label {
        case .slot(let slot):
            return speakers.first { $0.slot == slot }?.displayName ?? "Speaker \(slot + 1)"
        case .overlap: return "Overlap"
        case .unknown: return "Unknown"
        case .pending: return "Speaker ?"
        }
    }

    public static func timestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }

    /// One line per run of words from the same speaker: `[mm:ss] Name: words...`
    public static func transcriptText(segments: [TranscriptSegment], speakers: [SessionSpeaker]) -> String {
        var lines: [String] = []
        for segment in segments where !segment.words.isEmpty {
            var runStart = segment.words[0].start
            var runLabel = segment.words[0].speaker
            var runWords: [String] = []
            func flush() {
                guard !runWords.isEmpty else { return }
                let name = speakerName(for: runLabel, speakers: speakers)
                lines.append("[\(timestamp(runStart))] \(name): \(runWords.joined(separator: " "))")
            }
            for word in segment.words {
                if word.speaker == runLabel {
                    runWords.append(word.text)
                } else {
                    flush()
                    runLabel = word.speaker
                    runStart = word.start
                    runWords = [word.text]
                }
            }
            flush()
        }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    /// Markdown notes. Bullet text is copied verbatim, so LaTeX (`$...$`) survives untouched.
    public static func notesMarkdown(notes: LectureNotes?, sessionTitle: String) -> String {
        let title = notes?.title.isEmpty == false ? notes!.title : sessionTitle
        var out = "# \(title)\n"
        guard let notes, !notes.sections.isEmpty else {
            return out + "\n_No notes yet._\n"
        }
        for section in notes.sections {
            out += "\n## \(section.title)\n"
            for bullet in section.bullets {
                out += "\n- \(bullet.text)"
                if !bullet.sources.isEmpty {
                    out += " _(\(bullet.sources.map(String.init).joined(separator: ", ")))_"
                }
                out += "\n"
            }
        }
        return out
    }

    /// Safe, readable, unique session folder name:
    /// `2026-12-10-cells-and-dna-a1b2c3d4`. The UUID suffix makes collisions between
    /// same-title sessions practically impossible and the name never contains `/` or `..`.
    public static func sessionFolderName(title: String, createdAt: Date, id: UUID) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        let date = formatter.string(from: createdAt)
        let slug = slugify(title)
        let suffix = String(id.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        return "\(date)-\(slug)-\(suffix)"
    }

    static func slugify(_ title: String) -> String {
        var result = ""
        var lastWasDash = true // trims leading dashes
        for scalar in title.lowercased().unicodeScalars {
            let isWord = (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9")
            if isWord {
                result.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash {
                result.append("-")
                lastWasDash = true
            }
            if result.count >= 40 { break }
        }
        while result.hasSuffix("-") { result.removeLast() }
        return result.isEmpty ? "session" : result
    }
}
