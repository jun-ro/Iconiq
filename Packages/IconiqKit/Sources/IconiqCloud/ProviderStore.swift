import Foundation
import IconiqCore

public enum ProviderStoreError: Error, Equatable, Sendable {
    case emptyModel
    case emptyKey
    case insecureBaseURL
}

/// Stores `ProviderSettings` in `UserDefaults` (injected) and the API key
/// through `SecretStoring`. The key is never written to UserDefaults, a
/// file, or a log. With nothing saved, `settings()` returns the OpenCode
/// Go default so the app works (keyless, showing as off) out of the box.
public final class ProviderStore: @unchecked Sendable, ProviderConfiguring {
    public static let settingsKey = "iconiq.provider.settings"
    public static let secretName = "provider-api-key"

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
        (try? secrets.read(Self.secretName)) != nil
    }

    /// Reads the key for `LLMClient`. Synchronous-internal helper; the
    /// protocol has no key getter on purpose (keys should not go through
    /// a general settings API), so the client asks the store directly
    /// when it has one.
    public func apiKey() throws -> String? {
        let key = try secrets.read(Self.secretName)?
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
            try secrets.write(trimmedKey, for: Self.secretName)
        }
    }

    public func removeKey() async throws {
        try secrets.write(nil, for: Self.secretName)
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
