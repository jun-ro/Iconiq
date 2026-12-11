import Foundation
import IconiqCore

/// Refuses redirects to a different host or away from HTTPS. Sessions handed in from outside
/// cannot take this delegate, so `LLMClient` also checks the final URL of
/// every response against the request URL.
final class RedirectGuardDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let from = task.currentRequest?.url, let fromHost = from.host,
              let to = request.url, let toHost = to.host,
              fromHost.lowercased() == toHost.lowercased(),
              from.scheme?.lowercased() != "https" || to.scheme?.lowercased() == "https"
        else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// OpenAI-compatible `/chat/completions` client on an injected `URLSession`.
///
/// Sends a JSON Schema `response_format` only when the selected model is
/// known to support it (from the provider's models list); otherwise the
/// schema goes into the prompt as text. Tolerates ```json code fences and
/// ignores `reasoning` / `reasoning_content` fields. Errors map onto
/// `LLMError`; the API key, prompt and transcript are never logged (this
/// type logs nothing at all). Redirects to another host are refused.
/// Sends `User-Agent: Iconiq/<version>` always, and a stable
/// `x-opencode-session` only to OpenCode hosts. It never poses as another
/// client.
public final class LLMClient: @unchecked Sendable, LLMCompleting {
    private let provider: any ProviderConfiguring
    private let secrets: (any SecretStoring)?
    private let session: URLSession
    private let version: String
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var schemaSupportCache: [String: Bool] = [:]

    public init(
        provider: any ProviderConfiguring,
        secrets: (any SecretStoring)? = nil,
        session: URLSession? = nil,
        version: String = "1.0.0",
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.provider = provider
        self.secrets = secrets
        self.session = session ?? LLMClient.makeSession()
        self.version = version
        self.now = now
    }

    public static func makeSession(timeout: TimeInterval = 120) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration, delegate: RedirectGuardDelegate(), delegateQueue: nil)
    }

    // MARK: - complete

    public func complete(_ request: LLMRequest) async throws -> String {
        guard let settings = await provider.settings() else {
            throw LLMError.notConfigured
        }
        // Re-validate here so a hand-built settings value cannot downgrade
        // a preset to plain HTTP.
        guard (try? ProviderStore.validate(settings)) != nil else {
            throw LLMError.refused("The provider address is not a secure HTTPS address.")
        }
        guard let key = currentKey(for: settings) else {
            throw LLMError.notConfigured
        }

        let supportsSchema = await schemaSupport(for: request, settings: settings)
        let (data, http) = try await send(request, settings: settings, key: key, supportsSchema: supportsSchema)
        // A model can be listed as supporting schemas and still reject this
        // one. The prompt form works everywhere, so use it from now on.
        if supportsSchema, http.statusCode == 400 {
            lock.withLock { schemaSupportCache[Self.cacheKey(settings, settings.model)] = false }
            let (retryData, retryHTTP) = try await send(request, settings: settings, key: key, supportsSchema: false)
            return try content(data: retryData, http: retryHTTP)
        }
        return try content(data: data, http: http)
    }

    private func content(data: Data, http: HTTPURLResponse) throws -> String {
        if http.statusCode != 200 {
            throw Self.mapStatus(http, data: data, now: now())
        }
        return try Self.extractContent(data: data)
    }

    private func send(
        _ request: LLMRequest, settings: ProviderSettings, key: String, supportsSchema: Bool
    ) async throws -> (Data, HTTPURLResponse) {
        var urlRequest = URLRequest(url: Self.endpoint(settings.baseURL, "chat/completions"))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("Iconiq/\(version)", forHTTPHeaderField: "User-Agent")
        if Self.isOpenCodeHost(urlRequest.url) {
            urlRequest.setValue(request.sessionID, forHTTPHeaderField: "x-opencode-session")
        }

        var userText = request.user
        var body: [String: Any] = [
            "model": settings.model,
            "max_tokens": request.maxOutputTokens,
        ]
        if let temperature = request.temperature {
            body["temperature"] = temperature
        }
        var schemaObject: Any?
        if let schema = request.jsonSchema,
           let data = schema.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            schemaObject = parsed
        }
        if request.jsonSchema != nil, !supportsSchema, let schemaObject {
            let schemaText = String(data: (try? JSONSerialization.data(withJSONObject: schemaObject)) ?? Data(), encoding: .utf8) ?? ""
            userText += "\n\nReturn only one JSON object matching this JSON Schema:\n\(schemaText)"
        } else if supportsSchema, let schemaObject {
            body["response_format"] = [
                "type": "json_schema",
                "json_schema": [
                    "name": "note_patch",
                    "strict": true,
                    "schema": schemaObject,
                ],
            ]
        }
        body["messages"] = [
            ["role": "system", "content": request.system],
            ["role": "user", "content": userText],
        ]
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await perform(urlRequest)
        try checkRedirect(requestURL: urlRequest.url, response: response)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse
        }
        try checkRedirectStatus(http, requestURL: urlRequest.url)
        return (data, http)
    }

    // MARK: - models

    public func models() async throws -> [LLMModel] {
        guard let settings = await provider.settings() else {
            throw LLMError.notConfigured
        }
        let url = Self.modelsURL(for: settings)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("Iconiq/\(version)", forHTTPHeaderField: "User-Agent")
        if let key = currentKey(for: settings) {
            urlRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await perform(urlRequest)
        try checkRedirect(requestURL: url, response: response)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse
        }
        try checkRedirectStatus(http, requestURL: url)
        if http.statusCode != 200 {
            throw Self.mapStatus(http, data: data, now: now())
        }
        let models = Self.parseModels(data: data)
        lock.withLock {
            for model in models {
                schemaSupportCache[Self.cacheKey(settings, model.id)] = model.supportsJSONSchema
            }
        }
        return models
    }

    static func modelsURL(for settings: ProviderSettings) -> URL {
        if settings.preset == .custom {
            return endpoint(settings.baseURL, "models")
        }
        let preset = ProviderPresets.preset(for: settings.preset)
        // A changed base URL (a mirror of the same provider) keeps the
        // preset's models path only when the base is the preset's own.
        if settings.baseURL == preset.baseURL {
            return preset.modelsURL
        }
        return endpoint(settings.baseURL, "models")
    }

    // MARK: - internals

    private static func cacheKey(_ settings: ProviderSettings, _ model: String) -> String {
        "\(settings.baseURL.absoluteString) \(model)"
    }

    private func currentKey(for settings: ProviderSettings) -> String? {
        do { return try resolveKey(for: settings) } catch { return nil }
    }

    private func resolveKey(for settings: ProviderSettings) throws -> String? {
        if let secrets {
            let key = try secrets.read(ProviderStore.secretName(for: settings))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (key?.isEmpty == false) ? key : nil
        }
        if let store = provider as? ProviderStore {
            return try store.apiKey(for: settings)
        }
        return nil
    }

    private func schemaSupport(for request: LLMRequest, settings: ProviderSettings) async -> Bool {
        guard request.jsonSchema != nil else { return false }
        let cacheKey = Self.cacheKey(settings, settings.model)
        if let cached = lock.withLock({ schemaSupportCache[cacheKey] }) {
            return cached
        }
        // Best effort: if the list cannot be fetched, fall back to putting
        // the schema in the prompt, which every model can follow.
        // A model missing from a list we did get is remembered as "no".
        let listed = (try? await models()) != nil
        return lock.withLock { () -> Bool in
            if let known = schemaSupportCache[cacheKey] { return known }
            if listed { schemaSupportCache[cacheKey] = false }
            return false
        }
    }

    private func perform(_ urlRequest: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: urlRequest)
        } catch let error as URLError {
            if error.code == .cancelled {
                throw CancellationError()
            }
            switch error.code {
            case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
                 .dnsLookupFailed, .networkConnectionLost, .timedOut, .badServerResponse:
                throw LLMError.offline
            default:
                throw LLMError.offline
            }
        } catch is CancellationError {
            throw CancellationError()
        }
    }

    /// A 3xx the session did not follow (some redirect methods are not
    /// followed for POST) still must not send us to another host.
    private func checkRedirectStatus(_ http: HTTPURLResponse, requestURL: URL?) throws {
        guard (300...399).contains(http.statusCode),
              let location = http.value(forHTTPHeaderField: "Location"),
              let locationURL = URL(string: location),
              let locationHost = locationURL.host,
              let requestHost = requestURL?.host,
              locationHost.lowercased() != requestHost.lowercased()
        else { return }
        throw LLMError.refused("The provider tried to redirect this request to another server, so it was refused.")
    }

    private func checkRedirect(requestURL: URL?, response: URLResponse) throws {
        guard let requestHost = requestURL?.host, let finalHost = response.url?.host else { return }
        if requestHost.lowercased() != finalHost.lowercased() {
            throw LLMError.refused("The provider tried to redirect this request to another server, so it was refused.")
        }
    }

    static func endpoint(_ base: URL, _ path: String) -> URL {
        var result = base
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            result.appendPathComponent(String(component), isDirectory: false)
        }
        return result
    }

    static func isOpenCodeHost(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        return host == "opencode.ai" || host.hasSuffix(".opencode.ai")
    }
}

// MARK: - Response parsing and error mapping (pure, testable)

extension LLMClient {
    static let refusedPlainMessage = "The provider refused this request. Try another model or provider."

    static func extractContent(data: Data) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let first = choices.first
        else {
            throw LLMError.invalidResponse
        }
        if let finish = first["finish_reason"] as? String, finish == "length" {
            throw LLMError.truncated
        }
        guard let message = first["message"] as? [String: Any] else {
            throw LLMError.invalidResponse
        }
        // `reasoning` / `reasoning_content` fields are deliberately ignored.
        var text: String?
        if let content = message["content"] as? String {
            text = content
        } else if let parts = message["content"] as? [[String: Any]] {
            let joined = parts.compactMap { $0["text"] as? String }.joined()
            text = joined.isEmpty ? nil : joined
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LLMError.invalidResponse
        }
        return stripCodeFence(text)
    }

    static func stripCodeFence(_ text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return text }
        // Drop the opening fence line (``` or ```json).
        if let newline = trimmed.firstIndex(of: "\n") {
            trimmed = String(trimmed[trimmed.index(after: newline)...])
        } else {
            return text
        }
        trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("```") {
            trimmed = String(trimmed.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    static func mapStatus(_ http: HTTPURLResponse, data: Data, now: Date) -> LLMError {
        let status = http.statusCode
        let (errorType, _) = errorInfo(data: data)
        switch status {
        case 401:
            return .unauthorized
        case 403:
            return .refused(refusedPlainMessage)
        case 429:
            return .rateLimited(retryAfter: parseRetryAfter(http, now: now))
        case 400 where isRefusal(errorType: errorType, data: data):
            return .refused(refusedPlainMessage)
        default:
            return .server(status: status)
        }
    }

    private static func isRefusal(errorType: String?, data: Data) -> Bool {
        let haystacks = [errorType ?? "", errorMessage(data: data)].map { $0.lowercased() }
        let needles = ["refus", "content_policy", "content policy", "not allowed",
                       "missingsession", "entitlement", "freeusagelimit"]
        return haystacks.contains { haystack in needles.contains { haystack.contains($0) } }
    }

    static func errorInfo(data: Data) -> (type: String?, message: String?) {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any]
        else { return (nil, nil) }
        if let error = root["error"] as? [String: Any] {
            return (error["type"] as? String, error["message"] as? String)
        }
        if let error = root["error"] as? String {
            return (nil, error)
        }
        return (root["type"] as? String, root["message"] as? String)
    }

    static func errorMessage(data: Data) -> String {
        errorInfo(data: data).message ?? ""
    }

    static func parseRetryAfter(_ http: HTTPURLResponse, now: Date) -> TimeInterval? {
        guard let raw = http.value(forHTTPHeaderField: "Retry-After") else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if let seconds = TimeInterval(trimmed) {
            return max(0, seconds)
        }
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return max(0, date.timeIntervalSince(now))
            }
        }
        if let date = ISO8601DateFormatter().date(from: trimmed) {
            return max(0, date.timeIntervalSince(now))
        }
        return nil
    }

    /// Parses all three list shapes: OpenCode Go/Zen (`cost.text.input.price`
    /// or `cost.text.input` dict, `capabilities.structured_output`,
    /// `go.training`), OpenRouter (`pricing.prompt/completion` per-token
    /// strings, `supported_parameters`), and plain OpenAI (`data[].id`).
    /// Models that train on user data get that said in the name, because
    /// `LLMModel` has no field for it.
    static func parseModels(data: Data) -> [LLMModel] {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              let entries = root["data"] as? [[String: Any]]
        else { return [] }

        var results: [LLMModel] = []
        var seen = Set<String>()
        for entry in entries {
            guard let id = entry["id"] as? String, !id.isEmpty, seen.insert(id).inserted else { continue }
            if let type = entry["type"] as? String, type != "chat" { continue }
            var name = (entry["name"] as? String) ?? id
            var supports = false

            if let capabilities = entry["capabilities"] as? [String: Any],
               let flag = capabilities["structured_output"] as? Bool {
                supports = flag
            }
            if let parameters = entry["supported_parameters"] as? [String],
               parameters.contains("response_format") || parameters.contains("structured_outputs") {
                supports = true
            }

            var inputPrice: Double?
            var outputPrice: Double?
            if let cost = entry["cost"] as? [String: Any],
               let text = cost["text"] as? [String: Any] {
                inputPrice = priceValue(text["input"])
                outputPrice = priceValue(text["output"])
            }
            if let pricing = entry["pricing"] as? [String: Any] {
                // OpenRouter prices are strings per token.
                if let raw = pricing["prompt"] as? String, let value = Double(raw) {
                    inputPrice = value * 1_000_000
                }
                if let raw = pricing["completion"] as? String, let value = Double(raw) {
                    outputPrice = value * 1_000_000
                }
            }

            let trains = (entry["go"] as? [String: Any])?["training"] as? Bool == true
            if trains {
                name += " — may train on your data"
            }
            results.append(LLMModel(
                id: id, name: name, supportsJSONSchema: supports,
                inputPrice: inputPrice, outputPrice: outputPrice
            ))
        }
        return results
    }

    private static func priceValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let dict = value as? [String: Any],
           let number = dict["price"] as? NSNumber {
            return number.doubleValue
        }
        return nil
    }
}
