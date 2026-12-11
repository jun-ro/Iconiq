import Foundation

public struct ProviderSettings: Codable, Hashable, Sendable {
    public enum Preset: String, Codable, CaseIterable, Sendable {
        case openCodeZen, openCodeGo, openRouter, custom
    }

    public var preset: Preset
    /// Base URL before `/chat/completions`.
    public var baseURL: URL
    public var model: String

    public init(preset: Preset, baseURL: URL, model: String) {
        self.preset = preset
        self.baseURL = baseURL
        self.model = model
    }
}

public struct LLMRequest: Sendable {
    public var system: String
    public var user: String
    /// JSON Schema as UTF-8 text. Sent only if the model supports it.
    public var jsonSchema: String?
    public var maxOutputTokens: Int
    public var temperature: Double?
    /// Stable per lecture. Used for routing and prompt caching.
    public var sessionID: String

    public init(
        system: String, user: String, jsonSchema: String? = nil,
        maxOutputTokens: Int, temperature: Double? = 0.2, sessionID: String
    ) {
        self.system = system
        self.user = user
        self.jsonSchema = jsonSchema
        self.maxOutputTokens = maxOutputTokens
        self.temperature = temperature
        self.sessionID = sessionID
    }
}

public enum LLMError: Error, Equatable, Sendable {
    case notConfigured
    case unauthorized
    /// The provider does not accept this app or model with this key.
    case refused(String)
    case rateLimited(retryAfter: TimeInterval?)
    case offline
    case server(status: Int)
    case truncated
    case invalidResponse
}

public struct LLMModel: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var supportsJSONSchema: Bool
    /// US dollars per million tokens, if the provider reports them.
    public var inputPrice: Double?
    public var outputPrice: Double?

    public init(
        id: String, name: String, supportsJSONSchema: Bool = false,
        inputPrice: Double? = nil, outputPrice: Double? = nil
    ) {
        self.id = id
        self.name = name
        self.supportsJSONSchema = supportsJSONSchema
        self.inputPrice = inputPrice
        self.outputPrice = outputPrice
    }
}

public protocol LLMCompleting: Sendable {
    /// Returns the text of the reply.
    func complete(_ request: LLMRequest) async throws -> String
    func models() async throws -> [LLMModel]
}

public protocol ProviderConfiguring: Sendable {
    func settings() async -> ProviderSettings?
    func hasKey() async -> Bool
    /// `key == nil` keeps the saved key.
    func save(_ settings: ProviderSettings, key: String?) async throws
    func removeKey() async throws
}
