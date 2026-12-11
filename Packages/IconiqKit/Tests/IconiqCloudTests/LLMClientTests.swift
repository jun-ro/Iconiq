import XCTest
@testable import IconiqCloud
import IconiqCore

final class LLMClientTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    private func goClient() throws -> LLMClient {
        let (store, _) = try makeProviderStore(
            suite: makeSuite(), settings: ProviderPresets.defaultSettings
        )
        return LLMClient(provider: store, session: stubSession(), version: "9.9", now: { [fixedNow] in fixedNow })
    }

    private func request(schema: String? = nil) -> LLMRequest {
        LLMRequest(system: "sys", user: "usr", jsonSchema: schema, maxOutputTokens: 128, temperature: 0.2, sessionID: "lecture-42")
    }

    private static func chatBody(content: String, finishReason: String = "stop") -> Data {
        let body: [String: Any] = ["choices": [[
            "finish_reason": finishReason,
            "message": ["content": content, "reasoning_content": "thinking aloud"],
        ]]]
        return try! JSONSerialization.data(withJSONObject: body)
    }

    private func installChat(status: Int = 200, body: Data, headers: [String: String] = [:]) {
        StubURLProtocol.install(.respond { _ in (status, body, headers) })
    }

    func testCompleteStripsFencesIgnoresReasoningAndSendsHonestHeaders() async throws {
        installChat(body: Self.chatBody(content: "```json\n{\"ok\":true}\n```"))
        let client = try goClient()
        let text = try await client.complete(request())
        XCTAssertEqual(text, "{\"ok\":true}")

        let chatRequest = try XCTUnwrap(StubURLProtocol.requests.first { $0.url?.path.contains("chat/completions") == true })
        XCTAssertEqual(chatRequest.url?.absoluteString, "https://opencode.ai/inference/go/openai/v1/chat/completions")
        XCTAssertEqual(chatRequest.value(forHTTPHeaderField: "User-Agent"), "Iconiq/9.9")
        XCTAssertEqual(chatRequest.value(forHTTPHeaderField: "Authorization"), "Bearer test-key-value")
        XCTAssertEqual(chatRequest.value(forHTTPHeaderField: "x-opencode-session"), "lecture-42")
        let sent = try JSONSerialization.jsonObject(with: XCTUnwrap(chatRequest.httpBody)) as? [String: Any]
        XCTAssertEqual(sent?["model"] as? String, "deepseek-v4.1-flash")
    }

    func testNoSessionHeaderForNonOpenCodeHosts() async throws {
        let settings = ProviderPresets.preset(for: .openRouter).settings()
        let (store, _) = try makeProviderStore(suite: makeSuite(), settings: settings)
        let client = LLMClient(provider: store, session: stubSession(), version: "9.9", now: { [fixedNow] in fixedNow })
        installChat(body: Self.chatBody(content: "hi"))
        _ = try await client.complete(request())
        let chatRequest = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertNil(chatRequest.value(forHTTPHeaderField: "x-opencode-session"))
        XCTAssertEqual(chatRequest.value(forHTTPHeaderField: "User-Agent"), "Iconiq/9.9")
    }

    func testSchemaSentAsResponseFormatWhenModelSupportsIt() async throws {
        let modelsBody = """
        {"data":[{"id":"deepseek-v4.1-flash","name":"DeepSeek V4.1 Flash","capabilities":{"structured_output":true},"cost":{"text":{"input":{"price":0.15},"output":{"price":0.6}}},"go":{"training":false,"zdr":true}}]}
        """
        StubURLProtocol.install(.respond { urlRequest in
            if urlRequest.url?.path.contains("/models") == true {
                return (200, Data(modelsBody.utf8), [:])
            }
            return (200, Self.chatBody(content: "{}"), [:])
        })
        let client = try goClient()
        _ = try await client.complete(request(schema: "{\"type\":\"object\"}"))
        let chatRequest = try XCTUnwrap(StubURLProtocol.requests.first { $0.url?.path.contains("chat/completions") == true })
        let sent = try JSONSerialization.jsonObject(with: XCTUnwrap(chatRequest.httpBody)) as? [String: Any]
        let format = sent?["response_format"] as? [String: Any]
        XCTAssertEqual(format?["type"] as? String, "json_schema")
        let messages = sent?["messages"] as? [[String: Any]]
        XCTAssertEqual(messages?.last?["content"] as? String, "usr", "schema must not be in the prompt when sent properly")
    }

    func testSchemaGoesInPromptWhenModelDoesNotSupportIt() async throws {
        let modelsBody = """
        {"data":[{"id":"deepseek-v4.1-flash","name":"DeepSeek V4.1 Flash"}]}
        """
        StubURLProtocol.install(.respond { urlRequest in
            if urlRequest.url?.path.contains("/models") == true {
                return (200, Data(modelsBody.utf8), [:])
            }
            return (200, Self.chatBody(content: "{}"), [:])
        })
        let client = try goClient()
        _ = try await client.complete(request(schema: "{\"type\":\"object\"}"))
        let chatRequest = try XCTUnwrap(StubURLProtocol.requests.first { $0.url?.path.contains("chat/completions") == true })
        let sent = try JSONSerialization.jsonObject(with: XCTUnwrap(chatRequest.httpBody)) as? [String: Any]
        XCTAssertNil(sent?["response_format"])
        let messages = sent?["messages"] as? [[String: Any]]
        XCTAssertTrue((messages?.last?["content"] as? String ?? "").contains("JSON Schema"))
    }

    func testRejectedSchemaFallsBackToPromptAndIsRemembered() async throws {
        let modelsBody = """
        {"data":[{"id":"deepseek-v4.1-flash","capabilities":{"structured_output":true}}]}
        """
        StubURLProtocol.install(.respond { urlRequest in
            if urlRequest.url?.path.contains("/models") == true {
                return (200, Data(modelsBody.utf8), [:])
            }
            // Bodies arrive as streams; the stub has already recorded this one.
            let body = StubURLProtocol.requests.last?.httpBody ?? Data()
            if String(data: body, encoding: .utf8)?.contains("response_format") == true {
                return (400, Data("{\"error\":{\"message\":\"unsupported schema\"}}".utf8), [:])
            }
            return (200, Self.chatBody(content: "{}"), [:])
        })
        let client = try goClient()
        _ = try await client.complete(request(schema: "{\"type\":\"object\"}"))
        _ = try await client.complete(request(schema: "{\"type\":\"object\"}"))
        XCTAssertEqual(StubURLProtocol.requestCount, 4, "models, rejected schema, prompt form, prompt form")
    }

    func testErrorMapping() async throws {
        let client = try goClient()

        installChat(status: 401, body: Data("{\"error\":{\"type\":\"AuthError\",\"message\":\"bad key\"}}".utf8))
        await assertLLMError(.unauthorized) { try await client.complete(self.request()) }

        installChat(status: 403, body: Data("{\"error\":{\"type\":\"EntitlementError\",\"message\":\"provider secret detail\"}}".utf8))
        do {
            _ = try await client.complete(request())
            XCTFail("expected refusal")
        } catch let error as LLMError {
            guard case .refused(let message) = error else { return XCTFail("expected refused, got \(error)") }
            XCTAssertFalse(message.contains("provider secret detail"))
            XCTAssertFalse(message.isEmpty)
        }

        installChat(status: 500, body: Data())
        await assertLLMError(.server(status: 500)) { try await client.complete(self.request()) }

        installChat(body: Self.chatBody(content: "partial", finishReason: "length"))
        await assertLLMError(.truncated) { try await client.complete(self.request()) }

        installChat(body: Data("not json".utf8))
        await assertLLMError(.invalidResponse) { try await client.complete(self.request()) }
    }

    func testRetryAfterSecondsAndDateForms() async throws {
        let client = try goClient()
        installChat(status: 429, body: Data(), headers: ["Retry-After": "17"])
        await assertLLMError(.rateLimited(retryAfter: 17)) { try await client.complete(self.request()) }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let dateString = formatter.string(from: fixedNow.addingTimeInterval(42))
        installChat(status: 429, body: Data(), headers: ["Retry-After": dateString])
        await assertLLMError(.rateLimited(retryAfter: 42)) { try await client.complete(self.request()) }
    }

    func testOfflineMapping() async throws {
        StubURLProtocol.install(.fail { URLError(.notConnectedToInternet) })
        let client = try goClient()
        await assertLLMError(.offline) { try await client.complete(self.request()) }
    }

    func testCrossHostRedirectRefused() async throws {
        let client = try goClient()
        StubURLProtocol.install(.respond { urlRequest in
            if urlRequest.url?.host == "evil.example" {
                return (200, Self.chatBody(content: "pwned"), [:])
            }
            return (302, Data(), ["Location": "https://evil.example/chat/completions"])
        })
        await assertLLMError(.refused("The provider tried to redirect this request to another server, so it was refused.")) {
            try await client.complete(self.request())
        }
    }

    func testMissingKeyIsNotConfiguredAndMakesNoRequest() async {
        let suite = makeSuite()
        let store = ProviderStore(defaults: suite, secrets: MemorySecretStore())
        let client = LLMClient(provider: store, session: stubSession(), now: { [fixedNow] in fixedNow })
        installChat(body: Self.chatBody(content: "hi"))
        await assertLLMError(.notConfigured) { try await client.complete(self.request()) }
        XCTAssertEqual(StubURLProtocol.requestCount, 0)
    }

    func testModelsParsesGoFormatPricesSupportAndTrainingMark() async throws {
        let body = """
        {"data":[
          {"id":"deepseek-v4.1-flash","name":"DeepSeek V4.1 Flash","type":"chat","capabilities":{"structured_output":true},"cost":{"text":{"input":{"price":0.15},"output":{"price":0.6}}},"go":{"training":false,"zdr":true}},
          {"id":"beam-contributor","name":"Beam Contributor","type":"chat","capabilities":{"structured_output":true},"cost":{"text":{"input":{"price":0},"output":{"price":0}}},"go":{"training":true,"zdr":false}},
          {"id":"text-embedding-3-small","name":"embed","type":"embedding","capabilities":{}}
        ]}
        """
        installChat(body: Data(body.utf8))
        let models = try await goClient().models()
        XCTAssertEqual(models.map(\.id), ["deepseek-v4.1-flash", "beam-contributor"], "non-chat models excluded")
        XCTAssertTrue(models[0].supportsJSONSchema)
        XCTAssertEqual(models[0].inputPrice, 0.15)
        XCTAssertEqual(models[0].outputPrice, 0.6)
        XCTAssertEqual(models[0].name, "DeepSeek V4.1 Flash")
        XCTAssertTrue(models[1].name.contains("may train on your data"), models[1].name)
    }

    func testModelsParsesZenNumberPrices() async throws {
        let body = """
        {"data":[{"id":"deepseek-v4.1-flash","name":"DeepSeek V4.1 Flash","type":"chat","capabilities":{"structured_output":true},"cost":{"text":{"input":0.12,"output":0.48}}}]}
        """
        let settings = ProviderPresets.preset(for: .openCodeZen).settings()
        let (store, _) = try makeProviderStore(suite: makeSuite(), settings: settings)
        let client = LLMClient(provider: store, session: stubSession(), now: { [fixedNow] in fixedNow })
        installChat(body: Data(body.utf8))
        let models = try await client.models()
        XCTAssertEqual(models.first?.inputPrice, 0.12)
        XCTAssertEqual(models.first?.outputPrice, 0.48)
        XCTAssertEqual(StubURLProtocol.requests.first?.url?.absoluteString, "https://opencode.ai/inference/v1/models")
    }

    func testModelsParsesOpenRouterPerTokenPrices() async throws {
        let body = """
        {"data":[{"id":"openai/gpt-4o-mini","name":"GPT-4o Mini","pricing":{"prompt":"0.00000015","completion":"0.0000006"},"supported_parameters":["response_format"]}]}
        """
        let settings = ProviderPresets.preset(for: .openRouter).settings()
        let (store, _) = try makeProviderStore(suite: makeSuite(), settings: settings)
        let client = LLMClient(provider: store, session: stubSession(), now: { [fixedNow] in fixedNow })
        installChat(body: Data(body.utf8))
        let models = try await client.models()
        XCTAssertTrue(models.first?.supportsJSONSchema == true)
        XCTAssertEqual(models.first?.inputPrice ?? -1, 0.15, accuracy: 0.0001)
        XCTAssertEqual(models.first?.outputPrice ?? -1, 0.6, accuracy: 0.0001)
        XCTAssertEqual(StubURLProtocol.requests.first?.url?.absoluteString, "https://openrouter.ai/api/v1/models")
    }

    private func assertLLMError(
        _ expected: LLMError, file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> String
    ) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as LLMError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("expected \(expected), got \(error)", file: file, line: line)
        }
    }
}
