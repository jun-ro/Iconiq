import SwiftUI
import Observation
import IconiqCore

@MainActor
@Observable
final class SettingsModel {
    var syncKind: SyncKind = .off
    var serverURLText = ""
    var username = ""
    var folderName = "Iconiq"
    var password = ""
    var wifiOnly = true
    var includeVideos = true
    var syncMessage: String? = nil
    var syncStatus: SyncStatus = .off
    var googleClientID = ""

    var preset: ProviderSettings.Preset = .openCodeGo
    var baseURLText = ""
    var model = ""
    var apiKey = ""
    var hasKey = false
    var modelOptions: [LLMModel] = []
    var providerMessage: String? = nil

    var loaded = false

    func load(app: any AppControlling) async {
        guard !loaded else { return }
        loaded = true
        let s = await app.sync.settings()
        syncKind = s.kind
        serverURLText = s.serverURL?.absoluteString ?? ""
        username = s.username
        folderName = s.folderName
        wifiOnly = s.wifiOnly
        includeVideos = s.includeVideos
        googleClientID = await app.sync.googleClientID()

        if let p = await app.provider.settings() {
            preset = p.preset
            baseURLText = p.baseURL.absoluteString
            model = p.model
        } else {
            preset = .openCodeGo
            baseURLText = ProviderDefaults.baseURL(for: .openCodeGo).absoluteString
            model = ProviderDefaults.model(for: .openCodeGo)
        }
        hasKey = await app.provider.hasKey()
        modelOptions = (try? await app.llm.models()) ?? []
    }

    func followSync(app: any AppControlling) async {
        for await status in await app.sync.statuses() { syncStatus = status }
    }

    static func describe(_ status: SyncStatus) -> String {
        switch status {
        case .off: return "Sync is off. Sessions stay on this phone."
        case .idle(let last): return last.map { "Synced \($0.formatted(date: .omitted, time: .shortened))" } ?? "Ready to sync."
        case .syncing(let d, let t): return "Syncing… \(d) of \(t)"
        case .waitingForWiFi: return "Waiting for Wi-Fi."
        case .failed(let e): return PlainError.text(e)
        }
    }

    func selectPreset(_ preset: ProviderSettings.Preset) {
        self.preset = preset
        baseURLText = ProviderDefaults.baseURL(for: preset).absoluteString
        model = ProviderDefaults.model(for: preset)
        modelOptions = []
        // Keys are kept per server, so the saved one may belong to another.
        hasKey = false
        providerMessage = nil
    }

    /// The saved model may be missing from the server's list. Still show it.
    var pickerModels: [LLMModel] {
        if modelOptions.isEmpty || modelOptions.contains(where: { $0.id == model }) { return modelOptions }
        return [LLMModel(id: model, name: model, supportsJSONSchema: false)] + modelOptions
    }

    @discardableResult
    func saveSync(app: any AppControlling) async -> Bool {
        if syncKind == .googleDrive { await app.sync.setGoogleClientID(googleClientID) }
        let settings = SyncSettings(kind: syncKind,
                                      serverURL: URL(string: serverURLText.trimmingCharacters(in: .whitespaces)),
                                      username: username.trimmingCharacters(in: .whitespaces),
                                      folderName: folderName.isEmpty ? "Iconiq" : folderName,
                                      wifiOnly: wifiOnly, includeVideos: includeVideos)
        do {
            try await app.sync.save(settings, password: password.isEmpty ? nil : password)
            password = ""
            syncMessage = syncKind == .off ? nil : "Saved."
            return true
        } catch {
            syncMessage = PlainError.text(error)
            return false
        }
    }

    func signIn(app: any AppControlling) async {
        guard await saveSync(app: app) else { return }
        do {
            try await app.sync.connectGoogleDrive()
            syncMessage = "Signed in to Google."
            await app.sync.syncNow()
        } catch { syncMessage = PlainError.text(error) }
    }

    func testSync(app: any AppControlling) async {
        guard await saveSync(app: app) else { return }
        syncMessage = "Testing…"
        do {
            try await app.sync.test()
            syncMessage = "That folder works. Syncing is on."
            await app.sync.syncNow()
        } catch { syncMessage = PlainError.text(error) }
    }

    @discardableResult
    func saveProvider(app: any AppControlling) async -> Bool {
        guard let url = URL(string: baseURLText.trimmingCharacters(in: .whitespaces)), url.host != nil else {
            providerMessage = "That base URL is not valid."
            return false
        }
        do {
            try await app.provider.save(ProviderSettings(preset: preset, baseURL: url, model: model),
                                        key: apiKey.isEmpty ? nil : apiKey)
            apiKey = ""
            hasKey = await app.provider.hasKey()
            providerMessage = hasKey || preset == .custom
                ? "Saved. Notes will use \(ProviderDefaults.displayName(for: preset))."
                : "Saved. Paste an API key to turn notes on."
        } catch {
            providerMessage = PlainError.text(error)
            return false
        }
        // Lectures that still wait for notes can continue now.
        await app.refresh()
        return true
    }

    func testProvider(app: any AppControlling) async {
        guard await saveProvider(app: app) else { return }
        providerMessage = "Testing…"
        do {
            modelOptions = try await app.llm.models()
            // The model list is public, so only a real request proves the key.
            _ = try await app.llm.complete(LLMRequest(
                system: "Reply with the single word OK.", user: "OK?", maxOutputTokens: 512, sessionID: UUID().uuidString
            ))
            providerMessage = "That provider works. \(modelOptions.count) models available."
        } catch { providerMessage = PlainError.text(error) }
    }
}

struct SettingsView: View {
    var app: any AppControlling
    var onClose: () -> Void

    @State private var settings = SettingsModel()

    var body: some View {
        ZStack {
            IQ.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                TopBarView(leftSystem: nil, leftLabel: nil, onLeft: nil,
                           title: "Settings", rightSystem: "xmark", rightLabel: "Close", onRight: onClose)
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        syncSection
                        onPhoneSection
                        providerSection
                        Spacer().frame(height: 24)
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
                    .padding(.bottom, 24)
                }
            }
        }
        .task { await settings.load(app: app) }
        .task { await settings.followSync(app: app) }
    }

    // MARK: Sync

    @ViewBuilder
    private var syncSection: some View {
        sectionHeader("Sync folder")
        HStack(spacing: 2) {
            ForEach(SyncKind.allCases, id: \.self) { kind in
                Button {
                    settings.syncKind = kind
                    settings.syncMessage = nil
                    // Off has no form to save.
                    if kind == .off { Task { await settings.saveSync(app: app) } }
                } label: {
                    Text(kindName(kind)).font(IQ.captionBold)
                        .frame(maxWidth: .infinity).padding(.vertical, 9)
                        .background(settings.syncKind == kind ? IQ.cream : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(settings.syncKind == kind ? IQ.orangeDark : IQ.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(kindName(kind))
                .accessibilityAddTraits(settings.syncKind == kind ? [.isSelected] : [])
            }
        }
        .padding(4)
        .background(IQ.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

        if settings.syncKind == .off {
            IQRow { IQRowText(title: "Sessions stay on this phone") }
        } else {
            IQRow(selected: true) {
                IQRowText(title: settings.syncKind == .tailscale ? "My PC" : "My Drive",
                          message: "\(settings.folderName) folder · \(SettingsModel.describe(settings.syncStatus))", selected: true)
            }
            if settings.syncKind == .tailscale {
                fieldRow(title: "Address", text: $settings.serverURLText, prompt: "https://…")
                fieldRow(title: "User name", text: $settings.username, prompt: "From the setup script")
                fieldRow(title: "Password", text: $settings.password, prompt: "Only saved in your Keychain", secure: true)
            } else {
                fieldRow(title: "Client ID", text: $settings.googleClientID, prompt: "Your Google OAuth iOS client ID")
            }
            fieldRow(title: "Folder", text: $settings.folderName, prompt: "Iconiq")
            toggleRow(title: "Wi-Fi only", $settings.wifiOnly)
            toggleRow(title: "Include videos", $settings.includeVideos)
            HStack(spacing: 10) {
                Button("Save") { Task { await settings.saveSync(app: app) } }
                    .font(IQ.captionBold).padding(.horizontal, 14).padding(.vertical, 9)
                    .background(IQ.orange, in: Capsule()).foregroundStyle(IQ.orangeDark)
                Button("Test") { Task { await settings.testSync(app: app) } }
                    .font(IQ.captionBold).padding(.horizontal, 14).padding(.vertical, 9)
                    .background(IQ.raised, in: Capsule()).foregroundStyle(IQ.cream)
                if settings.syncKind == .googleDrive {
                    Button("Sign in") { Task { await settings.signIn(app: app) } }
                        .font(IQ.captionBold).foregroundStyle(IQ.orange)
                }
            }
            if let msg = settings.syncMessage {
                Text(msg).font(IQ.captionBold).foregroundStyle(IQ.muted)
            }
        }
    }

    // MARK: On this phone

    @ViewBuilder
    private var onPhoneSection: some View {
        sectionHeader("On this phone")
        ForEach([ModelID.nemotronSpeech, .appleSpeech, .speakerFocus, .voiceMatch, .speechCleanup], id: \.self) { model in
            ModelRow(app: app, model: model)
        }
        toggleRow(title: "Clean up speech", subtitle: "Hides \"um\" and repeats",
                  Binding(get: { app.cleanupEnabled }, set: { app.cleanupEnabled = $0 }))
        toggleRow(title: "Voice focus", subtitle: "Follows one speaker when you choose",
                  Binding(get: { app.speakerFocusEnabled }, set: { app.speakerFocusEnabled = $0 }))
        toggleRow(title: "Keep audio", subtitle: "Saves the recording, not just the transcript",
                  Binding(get: { app.keepAudio }, set: { app.keepAudio = $0 }))
        toggleRow(title: "Make lesson video automatically", subtitle: "Starts when a lecture finishes",
                  Binding(get: { app.autoMakeMedia }, set: { app.autoMakeMedia = $0 }))
        engineRow
    }

    private var engineRow: some View {
        choice("Speech engine", value: app.preferredEngine == .nemotron ? "Nemotron" : "Apple Speech") {
            Picker("Speech engine", selection: Binding(get: { app.preferredEngine }, set: { app.preferredEngine = $0 })) {
                Text("Apple Speech").tag(SpeechEngineID.apple)
                Text("Nemotron · 600 MB").tag(SpeechEngineID.nemotron)
            }
        }
    }

    private func choice<Options: View>(_ title: String, value: String,
                                       @ViewBuilder options: () -> Options) -> some View {
        Menu {
            options()
        } label: {
            IQRow {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(IQ.captionBold).foregroundStyle(IQ.muted)
                    Text(value).font(IQ.rowTitle).foregroundStyle(IQ.cream)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").font(IQ.captionBold).foregroundStyle(IQ.orange)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }

    // MARK: Provider

    @ViewBuilder
    private var providerSection: some View {
        sectionHeader("Notes provider")
        Text("\(ProviderDefaults.displayName(for: settings.preset)) will receive transcript text to make your notes. Nothing is sent until you save a key here and start a lecture. Audio is never sent to it.")
            .font(IQ.captionBold).foregroundStyle(IQ.softInk)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("Privacy. \(ProviderDefaults.displayName(for: settings.preset)) will receive transcript text to make your notes.")
        choice("Provider", value: ProviderDefaults.displayName(for: settings.preset)) {
            Picker("Provider", selection: Binding(get: { settings.preset }, set: {
                if settings.preset != $0 { settings.selectPreset($0) }
            })) {
                ForEach(ProviderDefaults.order, id: \.self) { p in
                    Text(ProviderDefaults.displayName(for: p)).tag(p)
                }
            }
        }
        if settings.preset == .openCodeGo {
            Text("OpenCode Go is meant for coding tools and may refuse lecture notes. If that happens, switch provider here.")
                .font(IQ.caption).foregroundStyle(IQ.muted)
        }
        fieldRow(title: "Base URL", text: $settings.baseURLText, prompt: "https://…")
        modelPickerRow
        fieldRow(title: "API key", text: $settings.apiKey,
                 prompt: settings.hasKey ? "Saved · Paste to replace" : "Paste your key", secure: true)
        HStack(spacing: 10) {
            Button("Save provider") { Task { await settings.saveProvider(app: app) } }
                .font(IQ.captionBold).padding(.horizontal, 14).padding(.vertical, 9)
                .background(IQ.orange, in: Capsule()).foregroundStyle(IQ.orangeDark)
            Button("Test") { Task { await settings.testProvider(app: app) } }
                .font(IQ.captionBold).padding(.horizontal, 14).padding(.vertical, 9)
                .background(IQ.raised, in: Capsule()).foregroundStyle(IQ.cream)
            if settings.hasKey {
                Button("Remove key") {
                    Task {
                        do {
                            try await app.provider.removeKey()
                            settings.hasKey = false
                            settings.providerMessage = "Key removed."
                        } catch { settings.providerMessage = PlainError.text(error) }
                    }
                }.font(IQ.captionBold).foregroundStyle(IQ.orange)
            }
        }
        if let msg = settings.providerMessage {
            Text(msg).font(IQ.captionBold).foregroundStyle(IQ.muted)
        }
    }

    @ViewBuilder
    private var modelPickerRow: some View {
        if settings.modelOptions.isEmpty {
            fieldRow(title: "Model", text: $settings.model, prompt: "Model ID")
        } else {
            let models = settings.pickerModels
            choice("Model", value: models.first(where: { $0.id == settings.model })?.name ?? settings.model) {
                Picker("Model", selection: $settings.model) {
                    ForEach(models) { m in Text(m.name).tag(m.id) }
                }
            }
        }
    }

    // MARK: Rows

    private func sectionHeader(_ title: String) -> some View {
        Text(title).font(IQ.captionBold).foregroundStyle(IQ.muted).padding(.top, 10)
    }

    private func kindName(_ kind: SyncKind) -> String {
        switch kind { case .off: return "Off"; case .tailscale: return "Tailscale"; case .googleDrive: return "Drive" }
    }

    @ViewBuilder
    private func fieldRow(title: String, text: Binding<String>, prompt: String, secure: Bool = false) -> some View {
        IQRow {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(IQ.captionBold).foregroundStyle(IQ.muted)
                Group {
                    if secure {
                        SecureField(prompt, text: text)
                    } else {
                        TextField(prompt, text: text, axis: .vertical)
                    }
                }
                .font(IQ.body).foregroundStyle(IQ.cream)
                .textInputAutocapitalization(.never).autocorrectionDisabled(true)
                .accessibilityLabel(title)
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func toggleRow(title: String, _ value: Binding<Bool>) -> some View {
        toggleRow(title: title, subtitle: nil, value)
    }

    @ViewBuilder
    private func toggleRow(title: String, subtitle: String?, _ value: Binding<Bool>) -> some View {
        IQRow {
            IQRowText(title: title, message: subtitle)
            Spacer()
            Button { value.wrappedValue.toggle() } label: {
                ZStack(alignment: value.wrappedValue ? .trailing : .leading) {
                    Capsule().fill(value.wrappedValue ? IQ.orange : IQ.avatarFill)
                        .frame(width: 46, height: 28)
                    Circle()
                        .fill(value.wrappedValue ? IQ.orangeDark : IQ.muted)
                        .frame(width: 20, height: 20)
                        .padding(4)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(value.wrappedValue ? "On" : "Off")
            .accessibilityAddTraits(value.wrappedValue ? [.isSelected] : [])
        }
    }
}

private struct ModelRow: View {
    var app: any AppControlling
    var model: ModelID
    @State private var state: ModelState = .notInstalled(approximateBytes: nil)

    var body: some View {
        IQRow {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(IQ.rowTitle)
                Text(detail).font(IQ.caption).foregroundStyle(IQ.muted)
                if case .downloading(let f) = state {
                    ProgressView(value: min(max(f, 0), 1)).tint(IQ.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            action
        }
        .task {
            for await update in await app.models.updates(for: model) { state = update }
            state = await app.models.state(of: model)
        }
    }

    private var name: String {
        switch model {
        case .appleSpeech: return "Apple Speech"
        case .nemotronSpeech: return "Nemotron speech"
        case .speakerFocus: return "Speaker focus"
        case .voiceMatch: return "Voice match"
        case .speechCleanup: return "Speech cleanup"
        }
    }

    private var detail: String {
        switch state {
        case .installed: return "Installed"
        case .downloading(let f): return "Downloading… \(Int(f * 100))%"
        case .notInstalled(let b): return IQFormat.bytes(b)
        case .failed(let m): return m.isEmpty ? "Download failed. Tap Retry." : m
        case .unavailable(let r): return r
        }
    }

    @ViewBuilder
    private var action: some View {
        switch state {
        case .installed:
            Button("Remove") { Task { try? await app.models.remove(model) } }
                .font(IQ.captionBold).foregroundStyle(IQ.orange)
        case .downloading:
            Button("Cancel") { Task { await app.models.cancel(model) } }
                .font(IQ.captionBold).foregroundStyle(IQ.muted)
        case .notInstalled:
            Button("Download") { Task { await app.models.install(model, allowCellular: false) } }
                .font(IQ.captionBold).padding(.horizontal, 12).padding(.vertical, 8)
                .background(IQ.orange, in: Capsule()).foregroundStyle(IQ.orangeDark)
        case .failed:
            Button("Retry") { Task { await app.models.install(model, allowCellular: false) } }
                .font(IQ.captionBold).padding(.horizontal, 12).padding(.vertical, 8)
                .background(IQ.orange, in: Capsule()).foregroundStyle(IQ.orangeDark)
        case .unavailable:
            EmptyView()
        }
    }
}
