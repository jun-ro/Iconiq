import Foundation
import IconiqCore

/// One built-in provider choice, in the order the architecture lists them:
/// OpenCode Go (default), OpenCode Zen, OpenRouter, custom.
public struct ProviderPreset: Hashable, Sendable, Identifiable {
    public var preset: ProviderSettings.Preset
    public var displayName: String
    /// OpenAI-compatible base URL, before `/chat/completions`.
    public var baseURL: URL
    /// Where the model list lives. This is not always `baseURL/models`:
    /// Go and Zen serve it from a different path than the inference base.
    public var modelsURL: URL
    public var defaultModel: String
    /// Fallback suggested model, or `nil` for custom (user supplies both).
    public var backupModel: String?
    /// One short, plain sentence about where transcript text goes.
    public var dataHandlingNote: String
    /// Only the custom preset may use plain HTTP, and only to localhost or
    /// private-network addresses. See `ProviderStore`.
    public var allowsLocalHTTP: Bool

    public var id: ProviderSettings.Preset { preset }

    public init(
        preset: ProviderSettings.Preset,
        displayName: String,
        baseURL: URL,
        modelsURL: URL,
        defaultModel: String,
        backupModel: String?,
        dataHandlingNote: String,
        allowsLocalHTTP: Bool = false
    ) {
        self.preset = preset
        self.displayName = displayName
        self.baseURL = baseURL
        self.modelsURL = modelsURL
        self.defaultModel = defaultModel
        self.backupModel = backupModel
        self.dataHandlingNote = dataHandlingNote
        self.allowsLocalHTTP = allowsLocalHTTP
    }

    public func settings(model: String? = nil) -> ProviderSettings {
        ProviderSettings(preset: preset, baseURL: baseURL, model: model ?? defaultModel)
    }
}

public enum ProviderPresets {
    /// In display order. Go is first and is the default everywhere.
    ///
    /// Checked against the live public docs and model list on 2026-12-10:
    /// the Go base URL, models endpoint, `deepseek-v4.1-flash` default and
    /// `glm-5.3-flash` backup below all match
    /// https://opencode.ai/inference/go/v1/models, and both models report
    /// `capabilities.structured_output == true`, `go.training == false` and
    /// `go.zdr == true` there. One wrinkle the architecture does not spell
    /// out: some Go/Zen models list a native API other than chat-completions
    /// (for example `responses` or `messages`); the docs say every text
    /// model also works through the other APIs by translation, but that was
    /// not verified with an authenticated call (we hold no key), so the
    /// client stays tolerant about response shape. Go traffic rules (own
    /// user agent, stable `x-opencode-session`, coding-agent traffic) and
    /// the per-model training flag in the live list also match the
    /// architecture and research notes.
    private static func url(_ string: String) -> URL {
        // Every literal below is a valid URL; the fallback only satisfies the compiler.
        URL(string: string) ?? URL(fileURLWithPath: "/")
    }

    public static let all: [ProviderPreset] = [
        ProviderPreset(
            preset: .openCodeGo,
            displayName: "OpenCode Go",
            baseURL: url("https://opencode.ai/inference/go/openai/v1"),
            modelsURL: url("https://opencode.ai/inference/go/v1/models"),
            defaultModel: "deepseek-v4.1-flash",
            backupModel: "glm-5.3-flash",
            dataHandlingNote: "Transcript text goes to OpenCode (US/EU). Go is meant for coding-agent traffic and may refuse lecture notes; models that train on your data are marked in the model list."
        ),
        ProviderPreset(
            preset: .openCodeZen,
            displayName: "OpenCode Zen",
            baseURL: url("https://opencode.ai/inference/openai/v1"),
            modelsURL: url("https://opencode.ai/inference/v1/models"),
            defaultModel: "deepseek-v4.1-flash",
            backupModel: "glm-5.3-flash",
            dataHandlingNote: "Transcript text goes to OpenCode and the model's provider. Paid Zen models are generally zero-retention with some provider exceptions (30-55 days for abuse monitoring on some); free Zen models may retain or train on your data and require the OpenCode client, so the presets default to paid models."
        ),
        ProviderPreset(
            preset: .openRouter,
            displayName: "OpenRouter",
            baseURL: url("https://openrouter.ai/api/v1"),
            modelsURL: url("https://openrouter.ai/api/v1/models"),
            defaultModel: "openai/gpt-4o-mini",
            backupModel: "deepseek/deepseek-chat",
            dataHandlingNote: "Transcript text goes to OpenRouter and on to the model's provider. Data policies vary by model and provider; check the model you pick."
        ),
        ProviderPreset(
            preset: .custom,
            displayName: "Custom",
            baseURL: url("https://your-server.example/v1"),
            modelsURL: url("https://your-server.example/v1/models"),
            defaultModel: "",
            backupModel: nil,
            dataHandlingNote: "Transcript text goes to the server you enter. Plain HTTP is allowed only for localhost and private-network addresses.",
            allowsLocalHTTP: true
        ),
    ]

    public static let `default` = all[0]

    public static func preset(for preset: ProviderSettings.Preset) -> ProviderPreset {
        all.first { $0.preset == preset } ?? `default`
    }

    public static var defaultSettings: ProviderSettings {
        `default`.settings()
    }
}
