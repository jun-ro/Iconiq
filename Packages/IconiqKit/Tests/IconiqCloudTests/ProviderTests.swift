import XCTest
@testable import IconiqCloud
import IconiqCore

final class ProviderTests: XCTestCase {
    func testPresetOrderDefaultsAndURLs() {
        XCTAssertEqual(ProviderPresets.all.map(\.preset), [.openCodeGo, .openCodeZen, .openRouter, .custom])
        let go = ProviderPresets.default
        XCTAssertEqual(go.preset, .openCodeGo)
        XCTAssertEqual(go.baseURL.absoluteString, "https://opencode.ai/inference/go/openai/v1")
        XCTAssertEqual(go.modelsURL.absoluteString, "https://opencode.ai/inference/go/v1/models")
        XCTAssertEqual(go.defaultModel, "deepseek-v4.1-flash")
        XCTAssertEqual(go.backupModel, "glm-5.3-flash")
        XCTAssertFalse(go.dataHandlingNote.isEmpty)

        let zen = ProviderPresets.preset(for: .openCodeZen)
        XCTAssertEqual(zen.baseURL.absoluteString, "https://opencode.ai/inference/openai/v1")
        XCTAssertEqual(zen.modelsURL.absoluteString, "https://opencode.ai/inference/v1/models")
        XCTAssertEqual(zen.defaultModel, "deepseek-v4.1-flash")
        XCTAssertEqual(zen.backupModel, "glm-5.3-flash")

        let openRouter = ProviderPresets.preset(for: .openRouter)
        XCTAssertEqual(openRouter.baseURL.absoluteString, "https://openrouter.ai/api/v1")
        XCTAssertFalse(openRouter.defaultModel.isEmpty)

        let custom = ProviderPresets.preset(for: .custom)
        XCTAssertNil(custom.backupModel)
        XCTAssertTrue(custom.allowsLocalHTTP)
        XCTAssertEqual(ProviderPresets.defaultSettings.preset, .openCodeGo)
        XCTAssertEqual(ProviderPresets.defaultSettings.model, "deepseek-v4.1-flash")
    }

    func testStoreDefaultsToGoAndRoundTripsWithoutStoringKeyInDefaults() async throws {
        let suite = makeSuite()
        let secrets = MemorySecretStore()
        let store = ProviderStore(defaults: suite, secrets: secrets)

        let initial = await store.settings()
        XCTAssertEqual(initial?.preset, .openCodeGo)
        XCTAssertEqual(initial?.model, "deepseek-v4.1-flash")
        var hasKey = await store.hasKey()
        XCTAssertFalse(hasKey)

        let settings = ProviderSettings(preset: .openRouter, baseURL: ProviderPresets.preset(for: .openRouter).baseURL, model: "openai/gpt-4o-mini")
        try await store.save(settings, key: "secret-key-123")
        let savedSettings = await store.settings()
        XCTAssertEqual(savedSettings, settings)
        hasKey = await store.hasKey()
        XCTAssertTrue(hasKey)
        XCTAssertEqual(try secrets.read(ProviderStore.secretName(for: settings)), "secret-key-123")
        // The key itself is not in UserDefaults.
        XCTAssertNil(suite.string(forKey: ProviderStore.secretName(for: settings)))
        XCTAssertNil(suite.string(forKey: "secret-key-123"))

        // key == nil keeps the saved key.
        try await store.save(settings, key: nil)
        hasKey = await store.hasKey()
        XCTAssertTrue(hasKey)

        try await store.removeKey()
        hasKey = await store.hasKey()
        XCTAssertFalse(hasKey)
        let settingsAfterRemove = await store.settings()
        XCTAssertEqual(settingsAfterRemove, settings)
    }

    func testEachProviderKeepsItsOwnKey() async throws {
        let store = ProviderStore(defaults: makeSuite(), secrets: MemorySecretStore())
        try await store.save(ProviderPresets.defaultSettings, key: "go-key")

        let openRouter = ProviderPresets.preset(for: .openRouter).settings()
        try await store.save(openRouter, key: nil)
        let hasOpenRouterKey = await store.hasKey()
        XCTAssertFalse(hasOpenRouterKey, "the Go key must not be used for OpenRouter")
        XCTAssertNil(try store.apiKey(for: openRouter))

        try await store.save(ProviderPresets.defaultSettings, key: nil)
        XCTAssertEqual(try store.apiKey(for: ProviderPresets.defaultSettings), "go-key")
    }

    func testSaveValidatesSchemeModelAndKey() async {
        let store = ProviderStore(defaults: makeSuite(), secrets: MemorySecretStore())
        func https(_ preset: ProviderSettings.Preset, _ url: String, model: String = "m") -> ProviderSettings {
            ProviderSettings(preset: preset, baseURL: URL(string: url)!, model: model)
        }
        // Plain HTTP to the public internet is refused for every preset.
        await assertThrowsStoreError { try await store.save(https(.openCodeGo, "http://opencode.ai/inference/go/openai/v1"), key: nil) }
        await assertThrowsStoreError { try await store.save(https(.custom, "http://8.8.8.8:11434/v1"), key: nil) }
        await assertThrowsStoreError { try await store.save(https(.custom, "http://example.com/v1"), key: nil) }
        // Custom HTTP to localhost / private addresses is allowed.
        try? await store.save(https(.custom, "http://localhost:11434/v1"), key: nil)
        try? await store.save(https(.custom, "http://192.168.1.20:11434/v1"), key: nil)
        try? await store.save(https(.custom, "http://10.0.0.5:11434/v1"), key: nil)
        try? await store.save(https(.custom, "http://[::1]:11434/v1"), key: nil)
        await assertThrowsStoreError { try await store.save(https(.custom, "https://example.com/v1", model: "  "), key: nil) }
        await assertThrowsStoreError { try await store.save(https(.custom, "https://example.com/v1"), key: "   ") }
        XCTAssertEqual(ProviderStore.isLocalOrPrivate(host: "172.16.0.9"), true)
        XCTAssertEqual(ProviderStore.isLocalOrPrivate(host: "172.32.0.9"), false)
        XCTAssertEqual(ProviderStore.isLocalOrPrivate(host: "mac.local"), true)
        XCTAssertEqual(ProviderStore.isLocalOrPrivate(host: "fd12:3456::1"), true)
        XCTAssertEqual(ProviderStore.isLocalOrPrivate(host: "fd.example.com"), false)
    }

    private func assertThrowsStoreError(
        _ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            try await body()
            XCTFail("expected throw", file: file, line: line)
        } catch {
            XCTAssertTrue(error is ProviderStoreError, "\(error)", file: file, line: line)
        }
    }
}
