import Foundation
import IconiqCore

public enum ProviderStoreError: Error, Equatable, Sendable {
    case emptyModel
    case emptyKey
    case insecureBaseURL
}

extension ProviderStoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .emptyModel: return "Enter a model name first."
        case .emptyKey: return "That key is empty."
        case .insecureBaseURL: return "The base URL must start with https."
        }
    }
}

/// Stores `ProviderSettings` in `UserDefaults` (injected) and the API key
/// through `SecretStoring`. The key is never written to UserDefaults, a
/// file, or a log. With nothing saved, `settings()` returns the OpenCode
/// Go default so the app works (keyless, showing as off) out of the box.
public final class ProviderStore: @unchecked Sendable, ProviderConfiguring {
    public static let settingsKey = "iconiq.provider.settings"
    private static let secretPrefix = "provider-api-key"

    /// Each server has its own key, so changing provider never sends one
    /// provider's key to another.
    public static func secretName(for settings: ProviderSettings) -> String {
        let host = settings.baseURL.host?.lowercased() ?? "unknown"
        let port = settings.baseURL.port.map { ":\($0)" } ?? ""
        return "\(secretPrefix).\(host)\(port)"
    }

    private let defaults: UserDefaults
    private let secrets: any SecretStoring

    public init(defaults: UserDefaults = .standard, secrets: any SecretStoring) {
        self.defaults = defaults
        self.secrets = secrets
    }

    public func settings() async -> ProviderSettings? {
        // `ProviderConfiguring.settings()` is optional; we always have a
        // value because the Go preset is the default.
        if let data = defaults.data(forKey: Self.settingsKey),
           let decoded = try? JSONDecoder().decode(ProviderSettings.self, from: data) {
            return decoded
        }
        return ProviderPresets.defaultSettings
    }

    public func hasKey() async -> Bool {
        guard let settings = await settings() else { return false }
        return ((try? apiKey(for: settings)) ?? nil) != nil
    }

    /// Reads the key for `LLMClient`. Synchronous-internal helper; the
    /// protocol has no key getter on purpose (keys should not go through
    /// a general settings API), so the client asks the store directly
    /// when it has one.
    public func apiKey(for settings: ProviderSettings) throws -> String? {
        let key = try secrets.read(Self.secretName(for: settings))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (key?.isEmpty == false) ? key : nil
    }

    public func save(_ settings: ProviderSettings, key: String?) async throws {
        let model = settings.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw ProviderStoreError.emptyModel }
        try Self.validate(settings)

        // Validate the key before writing anything.
        let trimmedKey = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedKey, trimmedKey.isEmpty {
            throw ProviderStoreError.emptyKey
        }

        let clean = ProviderSettings(preset: settings.preset, baseURL: settings.baseURL, model: model)
        defaults.set(try JSONEncoder().encode(clean), forKey: Self.settingsKey)
        if let trimmedKey {
            try secrets.write(trimmedKey, for: Self.secretName(for: clean))
        }
    }

    public func removeKey() async throws {
        guard let settings = await settings() else { return }
        try secrets.write(nil, for: Self.secretName(for: settings))
    }

    /// HTTPS only, except the custom preset may use HTTP to localhost or
    /// private-network addresses (a phone pointing at a home server).
    public static func validate(_ settings: ProviderSettings) throws {
        guard let scheme = settings.baseURL.scheme?.lowercased(),
              let host = settings.baseURL.host, !host.isEmpty
        else {
            throw ProviderStoreError.insecureBaseURL
        }
        if scheme == "https" { return }
        let preset = ProviderPresets.preset(for: settings.preset)
        if scheme == "http", preset.allowsLocalHTTP, isLocalOrPrivate(host: host) { return }
        throw ProviderStoreError.insecureBaseURL
    }

    public static func isLocalOrPrivate(host: String) -> Bool {
        let lowered = host.lowercased()
        if lowered == "localhost" || lowered.hasSuffix(".local") || lowered.hasSuffix(".localhost") {
            return true
        }
        if lowered == "::1" || lowered == "[::1]" { return true }
        let parts = lowered.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ Int($0) != nil }) else {
            // IPv6 unique-local (fc00::/7) and link-local (fe80::/10).
            // Only an address has a colon; "fd.example.com" is a public name.
            guard lowered.contains(":") else { return false }
            return lowered.hasPrefix("fc") || lowered.hasPrefix("fd") || lowered.hasPrefix("fe8")
                || lowered.hasPrefix("fe9") || lowered.hasPrefix("fea") || lowered.hasPrefix("feb")
        }
        let octets = parts.map { Int($0) ?? -1 }
        guard octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        if octets[0] == 127 || octets[0] == 10 { return true }          // loopback, private
        if octets[0] == 192 && octets[1] == 168 { return true }          // private
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true } // private
        if octets[0] == 169 && octets[1] == 254 { return true }          // link-local
        if octets[0] == 100 && (64...127).contains(octets[1]) { return true } // CGNAT (Tailscale)
        return false
    }
}
