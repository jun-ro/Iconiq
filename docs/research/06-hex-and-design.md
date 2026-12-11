# 06 — Hex (anomalyco/hex): what Iconiq can reuse, and an original design language

**Research date:** 2026-12-10 · **Source inspected:** shallow sparse clone (`--depth 1 --filter=blob:none`, sparse: `ios design docs site crates` + root files), HEAD `a6f80b94b5a21316307b66e4c96d721bc3e60012` (“fix(windows): drop DETACHED_PROCESS… (#3842)”). **No code or script from Hex was run.** All paths below are repo-relative to `anomalyco/hex`; line numbers are from that clone. Anything not directly evidenced is marked **unverified**.

## Summary (read this first)

1. **Hex on iOS is not a meeting/lecture recorder.** It is an iPhone-only dictation app + custom keyboard (`ios/project.yml:23-182`): containing app `HEXMobile`, keyboard extension `HEXKeyboard`, widgets/Live Activity extension `HEXWidgets`, unit tests, plus internal “Research” app/keyboard variants (`project.yml:207-369`). Meetings, speaker names, live chapters and notes exist on **desktop** (Rust, `src/meeting/`, not in this sparse checkout; evidenced via `docs/` only). Iconiq therefore gets **no iOS meeting/speaker code from Hex** — FluidAudio is pinned with `traits: []` explicitly to omit its Diarizer (`ios/project.yml:12-14`).
2. **Speech engine on iOS (the headline answer):** a three-way, OS- and memory-gated choice in `ios/HEXMobile/SpeechEngineChoice.swift:4-24,64-70`:
   - **iOS 26+:** Apple `SpeechAnalyzer` (`SpeechTranscriber`, falling back to `DictationTranscriber` for languages it lacks) — for almost everything; English stays on Parakeet only where Apple has no `SpeechTranscriber` and Parakeet fits in memory.
   - **Parakeet (downloaded, in-process):** NVIDIA Parakeet TDT 0.6B **v2**, Core ML conversion by FluidInference, run via **FluidAudio 0.18.5** (`ios/project.yml:9-14`; models/resolution in `ios/docs/acknowledgements.md:99-117`). A multilingual option downloads **Parakeet Ultra** (Moondream post-training of Parakeet TDT 0.6B v3, 632.2 MB) via FluidAudio’s `ModelHub` (`ios/docs/dictation.md:412-415,426-443`). A Labs 14-language Cohere Nano model also exists (`ios/HEXMobile/CohereNanoDownload.swift:5`) — treat as experimental, **unverified** for production use.
   - **Pre-iOS 26 fallback:** Apple `SFSpeechRecognizer` on-device only (`requiresOnDeviceRecognition`), model hosted by iOS, no download in-app (`ios/HEXMobile/OnDeviceSpeechTranscriber.swift:118-121`).
   For Iconiq (live lecture transcription, “very lightweight”) the transferable lesson is the **routing policy**: prefer the OS-hosted model (zero app memory/download), fall back to a downloaded model only where it fits, and remember a load that killed the app (`ParakeetLoadGuard`) so you do not retry it every launch (`SpeechEngineChoice.swift:20-33,47-60`).
3. **Background recording:** `UIBackgroundModes: [audio]` (`ios/project.yml:78-79`, also `ios/HEXMobile/Info.plist:63-66`), an `AVAudioEngine` “keepalive” discard-tap holding the mic/session between dictations for 5m/15m/1h (`AudioBackend.swift:216-249`, `ios/docs/dictation.md:50-74`), `AVAudioRecorder` writing **16 kHz mono PCM16 WAV** (`AudioBackend.swift:310-327`), and full interruption/route-change/media-reset handling (`AudioBackend.swift:5-14,524-626`). Critical difference for Iconiq: Hex **deletes each capture file after inference** (`ios/docs/dictation.md:20-21`) and caps app dictation at 60 s (`dictation.md:969-977`) — both wrong for a lecture. Iconiq must chunk, persist (with consent/retention), and treat 60 s as “nothing”.
4. **Models:** downloaded on demand, never bundled. Parakeet files live in the **App Group** `Library/Application Support/SpeechModels/<folder>` (so the keyboard can load them), excluded from backup, marked complete with a `.hex-complete` marker only once every file is present (`ios/HEXShared/SpeechModelStore.swift:8-70`). Downloads resume from `.partial`, are Wi-Fi-gated with an explicit “Use mobile data” opt-in, stall-watch and backoff-retry (`ios/HEXMobile/KeyboardParakeetDownload.swift:6-10,46-48`; `ios/HEXMobile/ParakeetUltraDownload.swift:8-9,39`). Apple Speech assets are reserved/installed via Apple’s own APIs with a ref-counted reservation cache (`ios/HEXMobile/AppleSpeechTranscriber.swift:6-23,250-270`).
5. **Speakers:** **none on iOS.** Desktop has two separate systems (docs only, code not inspected): (a) *Speaker names* read from call-app tiles (Slack huddles, Google Meet) on macOS/Windows (`docs/windows.md:387-388`); (b) *Labs › Speaker diarization* — pure-Rust **CAM++** audio-only diarization producing `Speaker 1, Speaker 2, …`, embeddings RAM-only/zeroized, single-meeting scope (`docs/releases/3.8.0.md:13`; model licence/scope `THIRD_PARTY_NOTICES.md:345-356`). Iconiq’s “focus on one speaker” needs its own diarization + picker; Hex iOS offers only the FluidAudio diarizer *omission* as a warning.
6. **Notes/chapters:** desktop-only, generated **after** the final transcript (which is published atomically first; notes “may fail, and can be regenerated later”) via Apple Intelligence on-device or OpenCode with a chosen/default model (`docs/streams.md:339-345`; `docs/cli.md:938-945`). Chapters are live, model-written, with boundaries “corrected/refined” after Stop (`docs/transcript-cli.md:111-116,329-334`). iOS Hex has no meeting notes — only an optional, off-by-default FoundationModels cleanup pass for dictation (`ios/docs/dictation.md:368-374`).
7. **Minimum iOS:** deployment target **iOS 18.0**, iPhone only (`TARGETED_DEVICE_FAMILY: 1`), Swift 6.0, Xcode 26.x, project generated by **XcodeGen ≥2.46.0** from `ios/project.yml` (`ios/project.yml:2-21,100`; `ios/docs/build-and-test.md:5-11`). Note the *effective* floor for the best path (SpeechAnalyzer) is iOS 26; iOS 18–25 uses Parakeet/`SFSpeechRecognizer` fallbacks.
8. **CI for iOS:** there is effectively **none for compile/test** — `ios/docs/verification.md:352-354`: “No CI job compiles or tests the iOS targets”. What exists: a GitHub workflow cuts `ios-beta-*` tags on a schedule and **Xcode Cloud** builds/distributes to TestFlight; `ios/ci_scripts/ci_post_clone.sh:1-33` runs `xcodegen generate` then resolves packages strictly from the checked-in `Package.resolved` (`.github/workflows/compile.yml` triggers only on desktop paths — inspected via `git show`, **unverified** as a checked-out file in this sparse clone). Iconiq should do the opposite: a real `xcodebuild test` gate.
9. **Design in one line:** near-black (`#070707` web / `#0A0B0D` iOS), one off-white ink, hairline white-opacity borders, Inter/system type with tight tracking, 12–18 pt radii, one white “contrast” primary per screen, no-bounce springs (0.25–0.30 s), and one memorable object — on the web a **glossy bean head** above a **physical, glowing keycap**; in iOS a **dot-matrix “Dot Scope”** that breathes with loudness. Iconiq should steal the *quiet, tactile, one-object* qualities with a **different** object (proposal §4: a flat “listening lens” ring — no face, no hexagon, no keycap).

---

## 1. Code

### 1.1 How `ios/` is built and structured

- **Generator, not a checked-in project:** `ios/project.yml` (XcodeGen ≥ 2.46.0, `options.minimumXcodeGenVersion`, lines 2-6) generates `HEXMobile.xcodeproj`; `xcodegen generate` + `xcodebuild test -project HEXMobile.xcodeproj -scheme HEXMobile` is the documented flow (`ios/docs/build-and-test.md:5-11`). This is a good pattern for a lightweight app: one readable YAML is the source of truth, the `.xcodeproj` is disposable.
- **Targets** (`ios/project.yml:22-369`): `HEXMobile` (app; embeds keyboard+widgets), `HEXKeyboard` (app-extension, `RequestsOpenAccess: true`, principal class `KeyboardViewController`), `HEXWidgets` (WidgetKit + Live Activities), `HEXMobileTests`, and internal `HEXMobileResearch`/`HEXKeyboardResearch`/`HEXResearchTests`/`HEXResearchUITests` behind `HEX_RESEARCH`. Sources are folder-based: `HEXMobile/`, `HEXShared/` (shared app+keyboard+widget code, incl. `HexTheme.swift`, `SpeechModelStore.swift`, `FullKeyboard/`), `HEXActivity/` (ActivityKit attributes + intents, shared by app and widgets).
- **Dependencies:** exactly one SPM package — FluidAudio `exactVersion: 0.18.5` with `traits: []` (`project.yml:9-14`; pinned revision in `ios/Package.resolved:7-10`). The comment is explicit: omit TTS/G2P (GPL/CC-BY-SA bundle!), Diarizer and `NemoTextProcessing` “so HEX and HEXKeyboard stay lean”. FoundationModels is weak-linked (`-weak_framework FoundationModels`, `project.yml:101-102`) so the app still runs where Apple Intelligence is absent.
- **Settings:** Swift 6.0, automatic signing, `MARKETING_VERSION: 9.0.0` for TestFlight (`project.yml:16-21,91-104`; rationale `ios/docs/releasing.md:11-19`). A Release post-build privacy audit script runs (`project.yml:105-111`) — worth copying the *idea*: fail the build if audio/transcript egress sneaks in.
- **Size discipline (directly relevant to “very lightweight”):** keyboard memory budgets are measured, not guessed — e.g. Parakeet load needs `1_400 << 20` bytes headroom checked via `os_proc_available_memory()` (`ios/HEXMobile/ParakeetTranscriber.swift:69-79`); the keyboard refuses work below measured limits (`ios/docs/dictation.md:37-43,452-466`). Iconiq should adopt budget objects like this from day one.

### 1.2 Speech engine and models on iOS (detail)

Routing (`ios/HEXMobile/SpeechEngineChoice.swift:14-70`): inputs are OS major version, `ProcessInfo.physicalMemory`, `os_proc_available_memory()`, and whether a previous Parakeet load killed the app. Rules: iOS ≥ 26 → Apple Speech unless English-without-`SpeechTranscriber` + Parakeet fits (≥ 5 GiB reported, `ParakeetTranscriber.fitsInMemory`, lines 63-67); iOS < 26 → Parakeet for English only on >3 GiB phones with room, else on-device `SFSpeechRecognizer` for everything (incl. all non-English, because “Parakeet hears Chinese as English words”, lines 20-24).

Engines:
- `ios/HEXMobile/AppleSpeechTranscriber.swift` — `SpeechAnalyzer` + `SpeechTranscriber`/`DictationTranscriber`, `modelRetention: .lingering` (lines 356-361), asset reservation ref-counting (lines 6-161), stall limits so the UI never hangs on “Checking the speech model” (lines 240-254), and a two-language merge path (lines 311-325 — **unverified** in depth).
- `ios/HEXMobile/ParakeetTranscriber.swift` — FluidAudio `AsrModels.load(version: .v2)` + `AsrManager` (lines 136-148, 206-222); download via `ModelHub.download(.parakeetV2, …)` resuming from `.partial` (lines 156-204). Model identity/licence: NVIDIA Parakeet TDT 0.6B v2, FluidInference Core ML conversion, **CC BY 4.0** (`ios/docs/acknowledgements.md:99-104`).
- `ios/HEXMobile/ParakeetUltraTranscriber.swift` / `ParakeetUltraModel.swift` / `ParakeetUltraDownload.swift` — Parakeet Ultra (v3-based, multilingual), **CC BY 4.0** (`acknowledgements.md:105-112`), 632.2 MB download, 25 languages (`ios/docs/dictation.md:382-415`).
- `ios/HEXMobile/OnDeviceSpeechTranscriber.swift` — pre-iOS 26 `SFSpeechRecognizer`, `requiresOnDeviceRecognition = true` (lines 118-121).
- Labs only: Cohere Nano (`CohereNanoTranscriber.swift`, `CohereNanoInstaller.swift`) — **unverified** maturity; do not build Iconiq on it without independent evaluation.

**Warning for Iconiq:** Hex’s Parakeet path is *batch* (whole clip → text) in the app; live streaming preview in the keyboard uses Apple Speech, or repeated whole-clip Parakeet reads every ≥1 s of audio (`ios/docs/dictation.md:304-321`). For lecture-length audio, prefer Apple `SpeechAnalyzer` streaming where available and chunk the rest; do not re-transcribe an ever-growing file.

### 1.3 Audio capture and background recording

- Session: `.playAndRecord`, input always set explicitly (`MicrophoneRoute`), `.measurement` by default, `.voiceChat` only for Voice Isolation, iOS 26+ high-quality Bluetooth mode where supported; keepalive stays on the built-in mic in `.measurement` so a warm session never holds a headset/car in call audio (`ios/HEXMobile/AudioBackend.swift:356-485`; summary `ios/docs/dictation.md:1053-1102`).
- Capture: `AVAudioRecorder` → 16 kHz mono 16-bit PCM WAV (lines 310-317), `isMeteringEnabled` for the level meter (line 325); normalized level = clamp((dB+48)/48) (lines 126-129) — this is what feeds the Dot Scope.
- Background: `audio` background mode (above) + `UIApplication.beginBackgroundTask` to finish transcription/insertion (`ios/HEXMobile/DictationController.swift:770-779,1347`; `ios/HEXMobile/LiveActivityCoordinator.swift:154-160`). With the screen locked, app/warm/Action-Button recording continues in the background up to Hex’s 60 s cap (`ios/docs/dictation.md:969-977`).
- Keepalive: `AVAudioEngine` input tap on bus 0, buffer 4,096, **samples discarded** (`AudioBackend.swift:233-238,519-522`) — the mic/session is held warm so the next dictation starts instantly in the keyboard. Restart backoff 1 s→30 s (`ios/docs/dictation.md:1066-1068`). **Battery/privacy cost:** the orange mic indicator shows for the whole warm window (`dictation.md:1123`) — Iconiq lectures *want* continuous recording, but must show state honestly (Live Activity) rather than hiding a warm mic.
- Resilience worth copying: interruption/route/media-reset notifications mapped to a small event enum (lines 5-14, 524-626); a stopped recorder is retained 5 s because its AudioQueue may still call back on another thread (`RetiredRecorders`, lines 58-89) — a subtle crash class Iconiq would otherwise rediscover.
- Lock-screen/UI: `LiveActivityCoordinator` + `ios/HEXActivity/HexActivityAttributes.swift` (attributes + `StopHexDictationIntent`/`CancelHexDictationIntent`, lines 25-58) give Dynamic Island/Lock Screen controls for system-intent dictations only (`ios/docs/dictation.md:1106-1115`). Iconiq should use the same pattern for lecture recording (with its own attribute type).

### 1.4 Model download and storage

- **Where:** App Group container `Library/Application Support/SpeechModels/` (fallback: own Application Support in unsigned simulator builds), `isExcludedFromBackup = true` (`ios/HEXShared/SpeechModelStore.swift:18-26,63-70`). Folder names must match FluidAudio’s repo names (`parakeet-tdt-0.6b-v2`, `parakeet-ultra`, lines 9-15) because FluidAudio’s loader finds files by name.
- **Completeness:** `.hex-complete` marker written only after a successful load/download (`SpeechModelStore.swift:49-61`; `ParakeetTranscriber.swift:151-152,194`). The keyboard loads only marked folders — a partial download can never be mistaken for a model. Legacy folders are renamed in place, never re-downloaded (`SpeechModelStore.swift:3-7`).
- **Download mechanics:** FluidAudio `ModelHub` streams each file to `.partial` and resumes by byte range; a 90 s stall limit (`ParakeetTranscriber.swift:81-83,170-178`); Ultra adds retry backoff 2/4/8/16/30 s, foreground-resume, and six-failures-then-ask (`ios/HEXMobile/ParakeetUltraDownload.swift:8-9,200-211,327-396`; `ios/docs/dictation.md:420-426`).
- **Network policy:** downloads auto-start only on unmetered Wi-Fi (`NWPathMonitor`: not cellular/hotspot/Low-Data-Mode), with a per-model “Use mobile data” opt-in persisted in the App Group; a download started on Wi-Fi *pauses* when Wi-Fi drops and resumes later (`ios/HEXMobile/KeyboardParakeetDownload.swift:6-10,46-48`; `ios/docs/dictation.md:468-477`). This exact UX is what Iconiq’s Settings › Model download should mirror.
- **Apple Speech assets:** installed/reserved through Apple APIs, ref-counted per locale, best-effort (a failed reservation does not block download) (`ios/HEXMobile/AppleSpeechTranscriber.swift:6-161,250-270`). Iconiq needs the same “asset may have been evicted” tolerance.
- **Not bundled:** neither the cleanup tagger (~28.5 MB, `ios/docs/build-and-test.md:17-20`) nor the typing LM is in the bundle; both download into Application Support/App Group (`build-and-test.md:17-27`). Lesson: **bundle zero model weights**; download on first use with progress, size, and Wi-Fi gating.

### 1.5 Speakers in meetings

- **iOS: none.** FluidAudio’s diarizer is compiled out (`traits: []`, `ios/project.yml:12-14`); a repo search of `ios/` finds no diarization/speaker-clustering code for lectures (**verified by inspection of the sparse tree; treat “none” as verified for this HEAD**).
- **Desktop (docs evidence only):** microphone = “You”, system audio = “Them” by default (`docs/transcript-cli.md:295-301`). *Speaker names* (`meetings.speaker_names`, macOS/Windows) name remote participants from call-app tiles — Slack huddles via UI Automation/MSAA every 0.5 s under a 400 ms budget (`docs/windows.md:387`), Google Meet via browser-window MSAA in Labs (`docs/windows.md:388`). *Speaker diarization* (Labs, off by default) is pure-Rust CAM++ on audio alone, `Speaker 1…`, RAM-only zeroized embeddings (`docs/releases/3.8.0.md:13`; `THIRD_PARTY_NOTICES.md:351-354`). Speaker identity in exports is an opaque per-meeting id (`s1`), with provenance `from: "call_app" | "calendar" | "user" | "voice"` (`docs/transcript-cli.md:274-279`).
- **For Iconiq:** the picker (“focus on one speaker”) has no Hex iOS precedent. Reuse only the *data-shape idea*: stable opaque speaker ids per session, a provenance field (voice-cluster vs user-named vs manual), and entries that omit the speaker when unsure (`docs/transcript-cli.md:300`). Diarization itself must be chosen/evaluated separately (FluidAudio diarizer is an option but was deliberately excluded by Hex for size; CAM++ weights are Apache-2.0 per `THIRD_PARTY_NOTICES.md:347-356` — model licence ≠ code licence, verify before shipping).

### 1.6 Meeting notes and chapters

- Desktop pipeline: final transcript + Markdown are written atomically and `complete` fires; notes are a **separate, later, failable** step (`docs/streams.md:339-345`). Title+summary source is selectable: `off | mac` (Apple Intelligence on-device, no fallback) `| opencode` (transcript sent to a chosen/default model) (`docs/cli.md:938-945`). History: meetings launched with Apple Intelligence titling/summarising on-device (`docs/releases/2.2.0.md:17-23`).
- Chapters: `meetings.live_chapters` records model-written title + one-line summary + span *during* the meeting; boundaries may be refined after Stop (`docs/transcript-cli.md:111-119,303-309,329-334`). A meeting with no chapters returns an empty list — “nothing is generated” on read (lines 114-115). Good pattern: **read paths never generate**; generation is explicit and stored (`title, summary, generated_at_ms`, lines 291-294).
- For Iconiq’s cloud-LLM real-time notes: adopt the same separation — transcript is truth, notes are a regenerable artefact with `generatedAt`, and chapter *boundaries* can be refined post-hoc while live chapter titles stream. Hex iOS’s only LLM-ish step is the dictation cleanup pass (FoundationModels, 2 s budget, timeout keeps raw text, `ios/docs/dictation.md:368-374`) — a useful failure-mode template (budget + fall back to raw), not a notes implementation.

### 1.7 Minimum iOS, CI

- Minimum: **iOS 18.0** deployment target (`ios/project.yml:5-6`); iPhone only (`TARGETED_DEVICE_FAMILY: "1"`, line 100); Xcode 26 (`xcodeVersion: "2660"`, line 7 — exact Xcode build mapping **unverified**). Features gate upward: SpeechAnalyzer iOS 26+, high-quality Bluetooth iOS 26+, etc.
- CI: **no compile/test CI for iOS** (`ios/docs/verification.md:352-354`). Release path is tag-driven: scheduled/manual `Release Hex Mobile` workflow cuts `ios-beta-*` (or `ios-beta-appstore-<version>`) tags; Xcode Cloud (triggered by tag prefix `ios-beta-`) archives and distributes to TestFlight (`ios/docs/releasing.md:8-19,30-33`; `.github/workflows/release-ios.yml` — read via `git show` from the remote tree, **unverified** as checked-out content). `ios/ci_scripts/ci_post_clone.sh:4-33` installs XcodeGen if needed, stamps the App Store version, generates the project, copies the checked-in `Package.resolved` into the workspace pins, and resolves with `-onlyUsePackageVersionsFromResolvedFile`. Iconiq: keep XcodeGen + pinned resolution, add a blocking `xcodebuild test` job.

### 1.8 Reusable code table

Attribution owed for every “Adapt” row (root MIT, `LICENSE:3`): *“Copyright (c) 2026 Christopher Langton. MIT License — see LICENSE.”* Inclusion is required in copies/substantial portions (`LICENSE:12-13`). “Idea” rows need no code attribution but are listed for provenance. Per-file licence verification: no Swift file sampled carries its own licence header; coverage rests on the repo-wide statement “Hex’s own source is covered by the root `LICENSE`” (`THIRD_PARTY_NOTICES.md:3-4`) — **verified at repo level, unverified per-file**.

| File (path) | What it does | Verdict for Iconiq | Licence check |
|---|---|---|---|
| `ios/HEXMobile/SpeechEngineChoice.swift` (79 lines) | OS/memory/load-guard engine routing | **Adapt the policy** (rewrite thresholds for lecture lengths) | Hex MIT (repo) |
| `ios/HEXMobile/AppleSpeechTranscriber.swift` | SpeechAnalyzer, asset reserve/release ref-count, stall limits | **Adapt selectively** (reservation cache + stall-limit ideas); it is entangled with dictation choices | Hex MIT (repo); Apple frameworks proprietary (system) |
| `ios/HEXMobile/ParakeetTranscriber.swift` | FluidAudio load/download, memory guard, progress feed (download 70 % / compile estimate) | **Adapt slimmed-down** (load guard + progress model); keep FluidAudio behind one protocol | Hex MIT; **FluidAudio Apache-2.0** (`ios/docs/acknowledgements.md:113-117`); **Parakeet v2 weights CC BY 4.0** (lines 99-104) |
| `ios/HEXShared/SpeechModelStore.swift` (71 lines) | App-Group model dir, backup exclusion, `.hex-complete` marker | **Adapt near-verbatim** (change group id/folder names) | Hex MIT (repo) |
| `ios/HEXMobile/KeyboardParakeetDownload.swift` | `NWPathMonitor` Wi-Fi gating, mobile-data opt-in | **Adapt** for Settings › Model download | Hex MIT (repo) |
| `ios/HEXMobile/AudioBackend.swift` (627 lines) | Session config, 16 kHz recorder, keepalive tap, interruption/route handling, retired-recorder retention | **Borrow patterns, rewrite smaller** (it serves keyboard+dictation styles Iconiq lacks) | Hex MIT (repo) |
| `ios/HEXShared/DotScope.swift` + `DotScopeShader.metal` | Metal dot-matrix level visual; loudness springs (rise τ≈35 ms, fall τ≈95 ms, glow followers) | **Borrow the signal chain** (envelope followers), implement a cheap SwiftUI/Canvas version in v1; Metal only if profiling demands | Hex MIT (repo) |
| `ios/HEXShared/HexTheme.swift` | Colour/radius/motion tokens, reveal modifiers | **Adapt tokens/motion/reveal** (rename); **do not copy `HexMarkView`** (brand mark, lines 200-244) | Hex MIT (code); mark = brand asset, exclude |
| `ios/HEXMobile/SettingsComponents.swift` | Cards, adaptive rows, custom segmented control with Dynamic Type stacking | **Adapt patterns** (stacking rule at ≥`.xxLarge`, lines 221-386) | Hex MIT (repo) |
| `ios/HEXMobile/LiveActivityCoordinator.swift`, `ios/HEXActivity/*` | Live Activity lifecycle under background tasks; Stop/Cancel intents | **Adapt lifecycle idea** with Iconiq’s own attributes | Hex MIT (repo) |
| `ios/HEXMobile/ContentView.swift` | Dictation home UI (Dot Scope bar, states) | **Reference only** (states/empty/loading choreography), do not copy structure wholesale | Hex MIT (repo) |
| `ios/HEXMobile/DictationController*.swift` | Generation-scoped jobs, warm session, handoff via App Group | **Idea only** (job generations + heartbeat + orphan recovery, `ios/docs/dictation.md:981-1007`); too keyboard-specific to transplant | Hex MIT (repo) |
| `ios/HEXKeyboard/*`, `ios/HEXShared/FullKeyboard/*` | Custom keyboard, typing models | **Skip** (Iconiq is not a keyboard) | Mixed — see §5 (typing data is CC BY/CC0/SCOWL, not MIT) |
| `ios/HEXMobile/CleanupV3/*` | Span-CRF transcript cleanup model runtime | **Skip for v1** (Iconiq has an LLM); note its installer pattern (hash-pinned zip, marker last) in `ios/docs/build-and-test.md:17-20` | Hex MIT (code); model base ModernBERT **Apache-2.0**, Hex fine-tune terms **unverified** (`THIRD_PARTY_NOTICES.md:332-343`) |
| `site/src/styles.css`, `site/src/glow.ts` | Web tokens, keycap/glow animation | **Reuse values as facts**; write original CSS/SwiftUI (do not lift the keycap/character implementation) | Hex MIT (repo) for code; Inter font licence **unverified** in-tree (Fontsource package, `site/package.json:19`) |
| `design/capture_capsule.sigil` | Desktop capture-capsule scene spec | **Reference only** for capsule grammar (desktop) | Hex MIT (repo) — **unverified** per-file; it is a *design spec*, not iOS code |

---

## 2. Design — exact tokens extracted from Hex

Two token sources exist and they agree in spirit but not in every hex value: the **website** (`site/src/styles.css`, the `anoma.ly/hex` hero) and **iOS** (`ios/HEXShared/HexTheme.swift`, `ios/HEXMobile/SettingsComponents.swift`, `ios/HEXShared/FullKeyboard/KeyboardTheme.swift`). A third, desktop Rune/OpenCode system is documented in `docs/design-system.md` (radii/type/spacing grammar). The table gives all three where they differ.

### 2.1 Token table

| Token | Website (`site/src/styles.css`) | iOS (`HexTheme.swift` unless noted) | Desktop (`docs/design-system.md`) |
|---|---|---|---|
| Background (deep) | `#070707` (`:root`, line 11; `.page`, line 51) | `bgDeep #0A0B0D` (line 5) | deep-background sidebar (§Spatial scale, lines 19-20) — exact hex **unverified** (lives in `rune-theme-opencode`, not in sparse tree) |
| Surface / layer | `rgba(242,242,239,0.025)` stack fill (line 1142); `0.04` command fill (line 551) | `bgBase #111316` (line 6), `layer01 #17191D` (7), `layer02 #202329` (8) | raised content panel; `layer_01` tiles (lines 209-215) |
| Border (hairline) | `rgba(242,242,239,0.07)` dividers (777), `0.10` card/segment track (595, 1140), `0.14` strong (549) | `borderWeak` white 6 % (line 14), `borderStrong` white 11 % (15); settings divider 0.5 pt `borderWeak` (`SettingsComponents.swift:120-129`) | hair `border_base` on capsule shell (Capsule grammar, line 164) |
| Text (primary) | `#f2f2ef` (line 10); headings `#f3f3f0` (480) | `textBase` white 94 % (line 10) | `text_base` |
| Text (muted) | `#9b9da3` (489, 608); secondary `#777b82` (673, 787); faint footer `#6f6f6f` (1003) | `textMuted` white 56 % (11), `textFaint` white 36 % (12) | `text_muted` / `text_faint` roles (lines 153-157) |
| Contrast (primary button) | bg `#f2f2ef`, ink `#0c0d0f`, border `#f2f2ef`→`#fff` on hover (517-535) | `bgContrast` white 96 %, `textContrast #0A0B0D` (17-18) | one `ButtonKind::Primary` per screen (lines 49-54) |
| Danger / success / warm | — (focus ring `#a9b9ff` 2 px, lines 138, 353, 397) | `danger #E54D42` (20), `dangerSurface` 14 % (21), `warmMic #FF9500` (22), `success #34C759` (23) | `danger` for destructive/armed only (line 53) |
| Accent (brand-adjacent) | keycap glow orange `rgba(255,164,56,0.52)`→`rgba(255,110,32,0.16)` (146); `warmPearl`/`agentBlue` are iOS-only (HexTheme 25-26) | `warmPearl (0.96,0.94,0.89)`, `agentBlue (0.78,0.86,0.97)` (lines 25-26) | — |
| Type family | **Inter Variable** 100–900 (`@font-face`, lines 1-7), stack lines 12-14; mono = system mono (560) | System fonts via Dynamic Type text styles (`.body`, `.subheadline`, `.footnote`, `.title3`…); no bundled font found (**verified in sampled views; “no bundled font anywhere” unverified**) | kit type tokens; six sizes (lines 137-139) |
| Display size/weight/tracking | `h1`: `clamp(2.65rem,6.5vw,5.5rem)`, weight **540**, tracking **−0.055em** (481-484) | `.title3.weight(.semibold)`, tracking **−0.2 pt** (`ContentView.swift:508-509,774-775`); onboarding `.title.semibold` tracking −0.4 (`OnboardingPieces.swift:80-81`) | headline 22/600/28 tracking −0.3 (line 147); display 18/600/24 (148) |
| Body size/weight/line | hero `clamp(1rem,1.45vw,1.12rem)` lh **1.65** (490-492); feature `0.875rem` lh 1.55 (822-825) | `.body` (17 pt) rows, `.footnote` detail, `lineSpacing(3)` on transcript (`ContentView.swift:698-699`) | body 14/400/21 (149); row title 13/440/20 (152); description 12/440/16 (153) |
| Small/meta | wordmark `0.8rem` w**620** ls **0.15em** (385-388); keycap label `0.9rem` w540 ls −0.01em (220-223); hint `0.72rem` w500 (239-241) | `.caption.weight(.medium)` tracking 0.1 (`ContentView.swift:924-925`); section header `.subheadline.weight(.medium)` muted | meta 11/440/12 (154); small-medium 11/530/12 (156) |
| Radii | buttons/cards/segment-track **0.8rem** (518, 596, 1141); segment pill **0.55rem** (607, 638); keycap **1.25rem**, cap 1rem, dish 0.75rem (123, 168, 190) | `cardRadius 18`, `controlRadius 8.5`, `pageMargin 16` (28-31); segment track r9 / pill r7 (`SettingsComponents.swift:356-380`); cards 14 in places (`ContentView.swift:971`) | concentric: badge 2, item 4, button 6, card 8, modal 10, capsule 14 (lines 124-135) |
| Spacing | hero gaps `clamp(1.4rem,3vh,2.2rem)` (445); page gutters `clamp(1.25rem,4vw,4rem)` (376-377); stack width `42.5rem` (733) | page margin 16; card rows pad h16/v10, min-height 54 @ScaledMetric (`SettingsComponents.swift:157-167,175-197`); section gap rhythm 12/28 (lines 63-74) | base **4 pt**, steps 2/4/8/12/16/24/32/48; gutter 32, edge 16, section gap 24, header 52, rows 48/60 (lines 82-116) |
| Shadows / elevation | keycap well: `0 22px 48px rgba(0,0,0,.82)`, `0 6px 16px .75`, inset top light, 1 px white 7 % ring (158-162); cap shadow (170-175) | mostly flat: hairline borders + layer fills; recessed well gradient stroke 0.75 pt (`HexTheme.swift:120-142`) | `elevation.overlay`/`floating` tokens (lines 164-165) — values **unverified** (external theme crate) |
| Glow | radial orange ellipse, blur 8 px (12 px pressed), opacity `0.62+0.34×pulse`, scale `0.98+0.06×pulse` (144-151); pressed opacity 1, scale 1.22 (276-282) | Dot Scope glow followers (fast τ45 ms/130 ms, slow τ150 ms/700 ms — `DotScope.swift:436-441`) | HUD Dot Scope shader is Hex-owned, outside kit (`docs/design-system.md:33-35`) |
| Primary button | min-h `3.25rem`, radius `0.8rem`, `0.92rem` w590, 160 ms colour fades (511-523); disabled = transparent, border 14 %, ink `#777b82` (537-542) | (settings use rows/toggles; contrast tokens above) | one Primary per screen; rows’ own buttons 24 pt (`lists::row_button`, line 190) |
| Segmented control | equal-width tabs, track border 10 %, pill fill white 10 %, slide **280 ms `cubic-bezier(0.32,0.72,0,1)`** (586-646); small choices variant (1175-1204) | track white 5.5 % r9, selected white 14 % r7, segment min-h 30 (@ScaledMetric subheadline), labels `.subheadline.weight(.medium)` (`SettingsComponents.swift:340-385`) | `segmented` piece exists (line 188) — exact metrics **unverified** |
| Motion | colour fades **160 ms ease** everywhere; keycap press **45 ms `cubic-bezier(0.12,0.9,0.25,1)`** + release **110 ms `cubic-bezier(0.22,1.35,0.36,1)`** (177-179, 287-289); gone/enter 320/420 ms `cubic-bezier(0.2,0.9,0.2,1)` (131-134, 314-317); glow period **2800 ms** ease-in-out (`site/src/glow.ts:6,21-25`) | springs **bounce 0**: stage **0.28 s**, settle **0.30 s**, tray **0.25 s**; reduce-motion fade **0.18 s** easeInOut (`HexTheme.swift:52-73`); reveals: opacity + scale ≥0.90 + blur ≤4 pt (76-99) | kit motion tokens; hover is **instant** (`Anim::INSTANT`, lines 62-73) |

### 2.2 The glossy character and the physical key (website)

**The head.** The hero’s living object is a WebGPU/WGSL SDF “Classic Glossy Bean” (`site/src/shout/gpu.js:264`), drawn in a box of `clamp(9.5rem, min(32vw,32vh,62cqh), 20rem)` — “3.2 head radii (head, hair and halo)” (`styles.css:94-96`; `site/src/shout/main.js:17`). The head shader (`gpu.js:390-541`) is an ellipse (`rx≈0.80`, `ry=1.0`, line 422) shaded as a glossy 3D form: studio-lift diffuse (438-439), a **softbox window reflection** arc plus a small catchlight and satin sheen (446-461), and a **Fresnel rim** — cool white on top, hot orange only under anger/saiyan intensity (463-470). Eyes are tall ellipses with gaze offset, brows, lids, blink and squint (472-531); the mouth is a continuous rig from closed smile-line to open cavity with teeth/tongue (300-388, 533-541). Jaw/roar deformation stretches the head only past `mouth≈0.35` (`roarStretch`, lines 418-425), keeping calm speech “relaxed & round”.

**Reaction to sound (important nuance):** on the website the mouth is driven by **pre-recorded voice-clip amplitude envelopes**, not a live microphone. `say()` stores `{env, start, rate, level}` and `mouthOpen()` samples the envelope at 50 Hz, interpolating between samples (`site/src/shout/main.js:386-402`); per-stage intensity scales it (`LEVEL = {1:0.22, 2:0.3, 3:0.8, 4:0.9, 5:1}`, line 393) so calm lines don’t open the mouth like screams. The head also bobs (`sin(t*1.25)*5 + sin(t*0.53)*2`, line 408; zero under reduced motion), tracks/gaze-shifts, blinks on a timer, and flinches/perks on impacts (lines 349-376, 912-919). **No `getUserMedia`/live-mic path was found in the inspected site code** — treat “reacts to live sound” as **unverified/false for the website**; the *iOS* Dot Scope is the genuinely live-reactive surface (below).

**The key.** Directly under/overlapping the head sits a physical keycap (124×102 px `.keycap`, `styles.css:115-135`): a dark well (`#040406`, heavy drop shadows + inset shadow + 1 px white-7% ring, 153-163), a cap with vertical gradient `#2A2D35 → #17191F → #0E1014 → #08090C` and 1 px top highlight (165-180), and a dished top face with radial sheen, warm glyph/label glow `text-shadow: 0 0 10px rgba(255,210,145,.28)` (182-212). It **travels**: hover `translateY(1.5px)`, pressed `7px` with `scaleX(1.035) scaleY(0.935)` squash in 45 ms, release spring-back in 110 ms with slight overshoot (`cubic-bezier(0.22,1.35,0.36,1)`), 261-295. Behind it, an orange radial **glow breathes on a 2.8 s ease-in-out cycle** (updated at 30 fps as `--glow-pulse`, `site/src/glow.ts:1-6,21-29`; `styles.css:142-151`) and flares on press. Reduced-motion freezes the glow at 0.78 opacity, removes transforms/transitions (`styles.css:1083-1108`).

**iOS equivalent object.** The keyboard/app use the **Dot Scope**: a braided dot-matrix whose power/height follows loudness through critically-damped springs and envelope followers (attack τ≈35 ms, release τ≈95 ms; glow fast/slow followers — `ios/HEXShared/DotScope.swift:384-441,766-792`), rendered by Metal (`DotScopeShader.metal`) with a static Canvas fallback badge for widgets (`HexTheme.swift:246-294`). Live words cross-fade in 0.3 s over a no-bounce spring; under Reduce Motion only a 0.2 s cross-fade remains and lines jump (`ios/docs/dictation.md:273-283`).

---

## 3. Proposed original visual language for Iconiq — “the listening lens”

Steal the **qualities** (near-black field, hairlines, one off-white ink, tiny warm accent, one tactile living object, almost no chrome/text, no-bounce motion, instant hover/press honesty), not the objects: **no bean head, no eyes/mouth, no hexagon mark, no Option-style keycap, no orange-glow key**. 

**The object: the Lens.** A single flat elliptical ring lying on the black field, seen slightly from above — like a ripple on dark water, or a lens resting on a lectern. Geometry: outer ellipse stroke (hairline, white 14 %), one inner ellipse (white 7 %), and a small solid core disc at centre. It is *not* a face and has no brand geometry (avoid the concentric-hexagon `HexMarkView`, `HexTheme.swift:200-244`).
- **Idle:** core at 35 % ink; breathing period 4.8 s, ±2 % scale, ±0.04 opacity (slower and quieter than Hex’s 2.8 s key glow — lectures are long).
- **Listening:** ring segments light from the **target speaker’s** loudness (warm amber, `ember` below); non-target speech shows as short cool-grey ticks on the far arc, never brightening the core. Envelope: attack τ 40 ms, release τ 120 ms (borrowed *numbers*, own implementation).
- **Pressed:** the whole lens sinks 5 pt and scales to 0.97 in 90 ms `easeOut`, releases in 220 ms no-bounce spring — tactile, but a lens “setting down”, not a keycap.
- **Paused/error:** ring dashes stop; core becomes hollow with a single hairline break at top (error) — state readable without text.

Everything else is quiet: hairline cards on a near-black ground, sentence-case labels, one white primary button per screen, all other actions as text rows. Colour is rationed: off-white = action/ink, amber = *the chosen speaker is speaking*, red = destructive/error only.

### 3.1 SwiftUI-ready tokens (proposal — original to Iconiq)

```swift
import SwiftUI

/// Iconiq design tokens. Near-black, quiet, tactile.
/// Values are Iconiq's own; they sit in the same family as Hex's published tokens
/// (see docs/research/06-hex-and-design.md §2) without copying Hex assets.
enum IQ {
    // MARK: Colour — one temperature, opacity does the work
    static let bg        = Color(red: 0x07/255, green: 0x07/255, blue: 0x08/255) // #070708
    static let bgRaised  = Color(red: 0x11/255, green: 0x12/255, blue: 0x14/255) // #111214
    static let bgSunken  = Color(red: 0x04/255, green: 0x04/255, blue: 0x05/255) // #040405
    static let ink       = Color(red: 0xF2/255, green: 0xF2/255, blue: 0xEF/255) // #F2F2EF
    static let inkMuted  = Color(red: 0x9B/255, green: 0x9D/255, blue: 0xA3/255) // #9B9DA3
    static let inkFaint  = Color(red: 0x77/255, green: 0x7B/255, blue: 0x82/255) // #777B82
    static let hairline  = Color.white.opacity(0.08)
    static let hairlineStrong = Color.white.opacity(0.14)
    static let primaryInk     = Color(red: 0x0C/255, green: 0x0C/255, blue: 0x0D/255) // on white button
    static let ember     = Color(red: 0xFF/255, green: 0x9A/255, blue: 0x3C/255) // target-speaker live only
    static let emberSurface = ember.opacity(0.14)
    static let danger    = Color(red: 0xE5/255, green: 0x4D/255, blue: 0x42/255)
    static let success   = Color(red: 0x34/255, green: 0xC7/255, blue: 0x59/255)
    static let focusRing = Color(red: 0xA9/255, green: 0xB9/255, blue: 0xFF/255)

    // MARK: Radius (concentric: inner = outer - inset) & spacing (4 pt base)
    static let rCard: CGFloat = 16
    static let rControl: CGFloat = 10
    static let rSegmentTrack: CGFloat = 10
    static let rSegmentPill: CGFloat = 7
    static let rPill: CGFloat = 999
    static let pageMargin: CGFloat = 20      // wider than Hex iOS (16): lectures = long reads
    static let gutter: CGFloat = 32          // text rail inside cards (Hex desktop grammar)
    static let s2: CGFloat = 2; static let s4: CGFloat = 4; static let s8: CGFloat = 8
    static let s12: CGFloat = 12; static let s16: CGFloat = 16; static let s24: CGFloat = 24
    static let s32: CGFloat = 32; static let s48: CGFloat = 48
    static let rowMinHeight: CGFloat = 52    // >=44pt targets; grows with Dynamic Type via @ScaledMetric

    // MARK: Type — system font, Dynamic Type only (no bundled font in v1).
    // Tracking: titles -0.2pt, display -0.55% handled by relative tracking scale below.
    static let display   = Font.system(.largeTitle, design: .default).weight(.semibold)
    static let title     = Font.system(.title3, design: .default).weight(.semibold)
    static let headline  = Font.system(.body, design: .default).weight(.medium)
    static let body      = Font.system(.body, design: .default)          // transcript/notes, lh via lineSpacing
    static let bodySmall = Font.system(.subheadline, design: .default)
    static let meta      = Font.system(.caption, design: .default).weight(.medium)
    static let clock     = Font.system(.subheadline, design: .default).weight(.medium).monospacedDigit()
    static let titleTracking: CGFloat = -0.2
    static let wordmarkTracking: CGFloat = 1.8   // small caps label feel, used sparingly

    // MARK: Motion — critically damped, no bounce (Hex-family values, Iconiq durations)
    static let springStage  = Animation.spring(duration: 0.28, bounce: 0)
    static let springSettle = Animation.spring(duration: 0.32, bounce: 0)
    static let springPress  = Animation.easeOut(duration: 0.09)
    static let springRelease = Animation.spring(duration: 0.22, bounce: 0)
    static let fadeReduced  = Animation.easeInOut(duration: 0.18)
    static let colourFade   = Animation.easeInOut(duration: 0.16)

    static func stage(reduceMotion: Bool) -> Animation { reduceMotion ? fadeReduced : springStage }
    static func settle(reduceMotion: Bool) -> Animation { reduceMotion ? fadeReduced : springSettle }

    // MARK: Elevation — hairlines first, shadow only for the floating lens/control bar
    static let lensShadowColor = Color.black.opacity(0.55)
    static let lensShadowRadius: CGFloat = 24
    static let lensShadowY: CGFloat = 12
}

/// The one living object: a flat elliptical "listening lens".
/// `level` 0...1 = smoothed loudness of the *target* speaker; `otherLevel` = anyone else.
struct IQLensView: View {
    var level: Float = 0
    var otherLevel: Float = 0
    var isRecording: Bool = false
    var isError: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathing = false

    var body: some View {
        ZStack {
            Ellipse().stroke(IQ.hairlineStrong, lineWidth: 1)
            Ellipse().stroke(IQ.hairline, lineWidth: 1).padding(10)
            // target-speaker arc: trimmed by level, ember only while recording
            Ellipse()
                .trim(from: 0, to: CGFloat(isRecording ? 0.18 + 0.55 * level : 0.0))
                .stroke(IQ.ember, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .padding(0)
                .opacity(isError ? 0 : 1)
            Circle()
                .fill(isError ? Color.clear : IQ.ink.opacity(0.35 + 0.65 * Double(level)))
                .frame(width: 10, height: 10)
                .overlay(Circle().stroke(IQ.ink.opacity(isError ? 0.5 : 0), lineWidth: 1))
        }
        .frame(width: 168, height: 104)
        .scaleEffect(reduceMotion ? 1 : (breathing ? 1.02 : 0.99))
        .animation(reduceMotion ? IQ.fadeReduced : .easeInOut(duration: 4.8).repeatForever(autoreverses: true),
                   value: breathing)
        .shadow(color: IQ.lensShadowColor, radius: IQ.lensShadowRadius, y: IQ.lensShadowY)
        .accessibilityHidden(true)   // state is spoken by the containing screen, never by the lens
        .onAppear { breathing = true }
    }
}
```

Notes on the sketch: the `Ellipse.trim` arc is a *behavioural* stand-in — production should drive arc length/opacity from the smoothed envelope (attack/release above), pause the breath animation when Reduce Motion is on, and freeze all pulsing in Low Power Mode (**unverified** on device; test).

### 3.2 Component rules derived from Hex (values in §2)

- **One primary per screen:** white pill (`bg ink`, ink `primaryInk`, height ≥ 52, radius `rPill` or `rControl`), 160 ms colour fade, disabled = transparent + `hairlineStrong` border + `inkFaint` text. Everything else is a text row or segment — never a second filled button (Hex desktop rule, `docs/design-system.md:49-54`; website `.download`, `styles.css:509-542`).
- **Segmented control:** track `white 5.5 %` r10 with 2 pt padding; selected pill `white 12 %` r7; unselected `inkMuted`; height 30 pt at `.subheadline` via `@ScaledMetric`; at Dynamic Type ≥ `.xxLarge` (or when labels don’t fit) stack segments full-width under the label, one per row max 2 lines (`SettingsComponents.swift:221-224,332-386` pattern). Slide the pill (280 ms cubic-bezier(0.32,0.72,0,1) on web; on iOS use `springStage`).
- **Cards/rows:** `bgRaised` fill, 1 pt `hairline`, radius 16, rows min-height 52, horizontal padding 16 (32 on the text rail for detail screens), dividers inset 16 at 0.5 pt. Hover/press fills only on whole-row targets; pressed row = `white 5 %` instantly (no fade), matching Hex’s “hover is instant” rule (`docs/design-system.md:62-73`).
- **Focus:** 2 pt `focusRing` outline, 3 pt offset (web value adopted for external keyboards/Switch Control).

## 4. Screen descriptions (Iconiq proposal)

Global: `bg #070708`, `pageMargin 20`, sentence-case copy, at most ~7 visible words of chrome per screen outside content. Navigation title is the *session title* (or “Iconiq” wordmark-style small caps on Home). The Lens appears on Home (idle, small), Live (large), and Finished (resting, dimmed) — one object, three postures.

### 4.1 Home — session list
- Top: small wordmark label (meta, tracking 1.8) left; gear icon-button right (44 pt hit area, `inkMuted` → `ink` on press).
- Centre (first run / empty state): Lens at 168 pt idle-breathing. One line: “No sessions yet.” One primary pill: “Start a session”. Below, meta line: “Transcription stays on this phone.” (only if true for the chosen engine — otherwise name the cloud notes step honestly).
- With sessions: list grouped by date (Today / Yesterday / Earlier), each row: title (headline), meta row (`12 Mar · 48 min · Dr Lee` in `inkFaint`), trailing chevron. Rows are 60 pt, press fills instantly. Pull to search field at Dynamic Type accessibility sizes.
- **Loading:** skeleton rows = `bgRaised` rounded rectangles at 25 % opacity, no shimmer animation under Reduce Motion (static blocks + “Loading…” meta text for VoiceOver).
- **Error:** hairline card, `dangerSurface` icon dot, one sentence + “Try again” text button. **Offline:** Home works fully offline; a single meta banner only when a *cloud* action (notes/images) is pending: “Notes will finish when you’re back online.” Recording/transcription never blocked by offline.

### 4.2 Live recording — transcript + notes
- Header: session title (title style, tracking −0.2), clock (`clock` style, tabular) with a 7 pt ember dot while the *target* speaker talks (`success` dot only for “recording OK” state in VoiceOver text, not colour-dependent).
- Lens centred near top (168×104), `level` = target-speaker envelope; other-speaker ticks on the far arc in `inkFaint`. Lens is `accessibilityHidden`; the screen’s VoiceOver label carries state (see §4.6).
- **Speaker picker chip** under the lens: current target name + chevron (“Dr Lee”), opens §4.3. If no target chosen: chip reads “Everyone” and the lens core stays cool white (no ember) — colour never the only signal.
- **Transcript** below: `.body`, lineSpacing 4, newest lines anchored at bottom; volatile (uncertain) tail in `inkMuted`, settled text in `ink`. Auto-scroll pauses on user scroll-up; “Catch up” pill appears. This mirrors Hex’s Live Words settle/muted-tail split (`ios/docs/dictation.md:259-283`) — words on screen are a preview; the stored transcript comes from the finalised segments, and the UI must not imply otherwise.
- **Notes pane:** segmented control `[Notes | Transcript]` (Transcript default while recording? — choose Notes-default only after first finalised note exists; **unverified** preference, A/B it). Notes stream in sections (hairline-separated, meta timestamps). Offline: notes area shows the queued state (“Listening noted locally — notes resume online”), transcript continues.
- Bottom control bar (floating, `bgRaised`, hairline, radius pill, lens shadow): Pause/Resume (icon + label), Stop (primary white pill “Finish”). Destructive “Discard” lives in an overflow (⋯) with two-step confirm (“Discard recording?” → “Discard”), `danger` only on the confirm button.
- **Interruption** (call/alarm/route loss): bar turns `dangerSurface`, one line (“Paused — call in progress”), auto-resume on `.shouldResume` if the user hasn’t taken over; audio before interruption is already chunk-persisted (unlike Hex dictation, nothing rides on a single temp file).

### 4.3 Speaker picker
- Sheet (radius 16 top corners, drag indicator): title “Who should Iconiq follow?”, subline meta “Only this voice is transcribed in focus mode.” (if focus is on).
- Rows per detected speaker: 28 pt avatar disc with initials (generated, no Hex assets), name (headline), meta (“Speaker 2 · heard 12 min”, or the user-given name), trailing checkmark when selected. “Everyone” row pinned at top. Renaming inline (text field, saved on pause, like Hex desktop `text_field` rule `docs/design-system.md:197`).
- Empty state (no speech yet): “No voices yet — speak for a few seconds.” + disabled rows. Loading: “Listening for voices…” with the lens mini (56 pt) breathing.
- VoiceOver: each row is one element (“Dr Lee, selected, heard 12 minutes”); roster changes are announced politely, never per-utterance.

### 4.4 Finished session — notes, images, videos
- Header: editable title (title style), meta (`48 min · 12 Mar · Everyone/Dr Lee`), hairline.
- Segmented `[Notes | Media]` (only show Media segment once any image/video exists; otherwise Media is a section at the bottom of Notes? — pick segment-gated-by-content, **unverified**).
- Notes: sections with meta timestamps, tap a timestamp → jumps transcript to that moment, highlights the entry (`emberSurface` 0.14 for 1.2 s unless Reduce Motion → static outline). “Regenerate notes” is a secondary row-button (never a second primary).
- Media: grid (2 columns ≥ 360 pt width, 1 column below), each tile radius 12, hairline border, caption meta below (prompt line, truncated 2 lines). Loading tiles: `bgSunken` blocks with centred meta “Making…”. Failed tile: `dangerSurface` wash + “Couldn’t make this — Try again”. Offline: tiles queued with “Waiting for connection”, local transcript/notes unaffected.
- Transcript (via segment or “Full transcript” link row): speaker-labelled entries, `source`/speaker provenance retained (cf. §1.5 data shape), entries for the focused speaker grouped under their name, others muted.

### 4.5 Settings — API key + model download
- Sections (section header = `inkMuted` subheadline-medium, card below, Hex `SettingsComponents` grammar): **Speech**, **Notes & media (cloud)**, **Privacy**, **About**.
- Speech model row(s): current engine name + size (“Apple Speech — on this phone” / “Parakeet English — 464 MB on this phone” — sizes from Hex’s published figures are *Hex’s*; **measure Iconiq’s own before quoting**). Download row: progress bar (white on `white 8 %` track, radius pill), bytes (“123.4 MB of 632.2 MB” pattern), Wi-Fi gate line “Downloads on Wi-Fi” + “Use mobile data” text button (state persisted per model, §1.4); cancel button while downloading; after six failed tries → plain-words error + Retry/Remove (pattern `ParakeetUltraDownload.swift:365-396`). Switching models keeps the old until the new has downloaded **and loaded once** (`ios/docs/dictation.md:386-396` pattern).
- API key row: `SecureField` in a hairline field (radius `rControl`, `bgSunken`), “Paste” button, helper meta “Stored in Keychain. Used only for notes and media.” Never log the key; show validation state as text (“Key saved” / “That key was refused”) not colour alone. Model/provider picker as a segmented control or menu-value row (stacks under label at ≥`.xxLarge`).
- Privacy: toggles (switch tint `success` per Hex settings, `SettingsComponents.swift:163`) — “Keep audio after transcription” (default **off**, with retention picker), “Cloud notes” (default on only with a key set; honest subline naming the provider), each row title+one-phrase description, no trailing periods on descriptions (Hex copy rule, `docs/design-system.md:228-232`).
- Acknowledgements row: opens a plain list crediting MIT (Hex, if code reused), Apache-2.0 (FluidAudio), CC BY 4.0 (Parakeet weights + attribution string), Apple frameworks — see §5. This screen is a *requirement*, not decoration, if any table row in §1.8 is adapted.

### 4.6 States, Dynamic Type, VoiceOver, Reduce Motion (all screens)

- **Empty:** lens idle + one sentence + one primary (Home); speaker picker (§4.3); Media (“Nothing made yet — Finish a session to make images and videos.” with the primary action contextual).
- **Loading:** static skeleton blocks (no animated shimmer when Reduce Motion on); determinate bars whenever bytes/chunks are known; VoiceOver announces progress only at coarse steps (the Hex download UI exposes percent as accessibility value, `CohereNanoDownload.swift:343-346` pattern).
- **Error:** hairline/`dangerSurface` card, one plain sentence, one recovery action; never a raw framework error string (Hex’s `ParakeetTranscriber` maps FluidAudio errors to plain sentences, lines 195-202 — copy the *pattern*).
- **Offline:** recording/transcription/search-of-local-data keep working; cloud-dependent surfaces (notes streaming, media generation, model download) queue with explicit text and resume automatically; downloads pause off-Wi-Fi per policy (§1.4). No global “You’re offline” modal.
- **Dynamic Type:** text styles only (no fixed point sizes for text); rows stack label-above-control from `.xxLarge` up (Hex rule §2.1); transcript/notes lineSpacing scales via `@ScaledMetric`; lens is decorative-fixed but never clips text; test at AX5 with the picker sheet (rows wrap, segments become vertical list).
- **VoiceOver:** lens `accessibilityHidden(true)`; live region announces state changes only (“Recording, following Dr Lee”, “Paused — call interrupted”, “Notes ready”) — **never** per-word transcript updates; transcript is a single scrollable element with a “Finish dictation/recording” custom action (Hex Live Words precedent, `ios/docs/dictation.md:272-273`); every icon button has a label; focus ring token (`IQ.focusRing`) is 2 pt.
- **Reduce Motion:** `@Environment(\.accessibilityReduceMotion)` everywhere: springs → 0.18 s easeInOut fades, lens breath/pulse frozen (core opacity still reflects `level` at coarse steps or holds steady — choose steady + text state, **unverified** preference), skeleton shimmer off, timestamp highlight becomes a persistent outline until next tap. Hex’s own mapping is `HexTheme.swift:63-73` (stage/settle/tray → `reducedFade`).

---

## 5. Licensing notes

**Root licence (verified):** `LICENSE:1-21` — MIT, “Copyright (c) 2026 Christopher Langton”. Permission includes use/copy/modify/distribute/sublicense/sell; condition: the copyright + permission notice “shall be included in all copies or substantial portions” (lines 12-13). `THIRD_PARTY_NOTICES.md:3-9` states Hex’s own source is covered by the root `LICENSE`, models are downloaded under their own licences, and weights are not shipped. **Attribution owed if any §1.8 “Adapt” code lands:** include the MIT text with Christopher Langton’s copyright in Iconiq’s Acknowledgements (§4.5) and repo `LICENSE`/`NOTICE`.

**Not covered by Hex’s MIT (do not copy under that assumption):**
- **Brand assets — exclude entirely:** the Hex name/wordmark, the concentric-hexagon mark (`HexTheme.swift:200-244`, comment: “Hex’s concentric-hexagon brand mark”), the glossy bean character and its shaders/art (`site/src/shout/*`, `site/src/App.tsx`), the WhatsNew imagery (`ios/HEXMobile/Assets.xcassets/WhatsNew/*` — provenance **unverified**), and `app/AppIcon.icon` (referenced `ios/project.yml:30`; **not in this sparse checkout — unverified**). MIT covers copyright in code; it does not grant trademark/brand or likeness rights. Iconiq must use its own name, mark, object and icon (hence the Lens, §3).
- **FluidAudio — Apache-2.0** (not MIT): `ios/docs/acknowledgements.md:113-117`; pinned 0.18.5 `traits: []` avoids its GPL/CC-BY-SA G2P bundle (that bundle must stay excluded). If Iconiq enables FluidAudio’s diarizer/TTS traits, licences change — **verify upstream before enabling**.
- **Speech model weights — separate licences, downloaded not bundled:** Parakeet v2/v3 + Ultra **CC BY 4.0** (attribution required; `acknowledgements.md:99-112`, `THIRD_PARTY_NOTICES.md:11-189`); Parakeet Unified English **NVIDIA Open Model License** (`THIRD_PARTY_NOTICES.md:164-173`); Orukeet **CC BY-SA 4.0** ShareAlike (`THIRD_PARTY_NOTICES.md:32-136`) — avoid unless ShareAlike is acceptable; Cohere/Qwen3-ASR/Whisper-turbo etc. Apache/MIT per model (`THIRD_PARTY_NOTICES.md:191-330`). Desktop GGUFs are *conversions* by third parties — Iconiq should download FluidInference’s Core ML builds (as Hex iOS does) and carry the CC BY attributions.
- **CAM++ speaker model — Apache-2.0** (`THIRD_PARTY_NOTICES.md:345-356`); embeddings RAM-only in Hex. Iconiq’s diarization choice needs its own licence check (**unverified** until chosen).
- **Typing-model data in `ios/HEXKeyboard/TypingModel/*` — not MIT:** Google Books Ngram **CC BY 3.0**, Leipzig **CC BY 4.0**, SCOWL permissive-with-notice, NB/PT corpora CC BY 4.0, LDNOOBW **CC BY 4.0** (`ios/docs/acknowledgements.md:7-98`). Iconiq has no keyboard; copy nothing from here.
- **Cleanup tagger model:** base ModernBERT Apache-2.0; Hex’s fine-tuned weights download from a Hex release — reuse terms for the *weights* are **unverified** from the sparse tree (`THIRD_PARTY_NOTICES.md:332-343`). Skip (§1.8).
- **Site fonts/icons:** Inter Variable via Fontsource (`site/package.json:19,26`) — font licence **unverified** in-tree (no licence file found under `site/` in this checkout; check Fontsource/Inter upstream before bundling). Lucide icons named in `THIRD_PARTY_NOTICES.md:450-507` are **ISC (Lucide) / MIT (Feather-derived subset)** — that notice covers specific `assets/icons/` files (not in sparse tree), **not** iOS SF Symbols and not the character art. Unicode emoji data carries `ios/HEXShared/FullKeyboard/Emoji/LICENSE-Unicode.txt` (found in-tree).
- **Apple frameworks/SDKs** (SpeechAnalyzer, FoundationModels, ActivityKit): proprietary system frameworks, governed by Apple’s SDK/licence terms — **unverified** beyond their presence; no redistribution issue for linking, but App Store rules apply.

**Practical rule for Iconiq:** adapt code only from the “Adapt” rows of §1.8; keep a `NOTICE` file listing (1) Hex MIT (Christopher Langton, 2026) for adapted Swift files (name them), (2) FluidAudio Apache-2.0 if used, (3) CC BY 4.0 attributions for any Parakeet weights downloaded, (4) any diarization model licence once chosen. Everything else from Hex is *read-and-learn*, not copied.

---

## 6. Sources

Repository (cloned 2026-12-10, HEAD `a6f80b9…`, sparse as specified; no Hex code executed):

- Licence/attribution: `LICENSE`, `THIRD_PARTY_NOTICES.md`, `AGENTS.md`, `ROADMAP.md`, `README.md` (meeting MCP tools, lines 115-116).
- iOS build/structure: `ios/project.yml`, `ios/Package.resolved`, `ios/docs/build-and-test.md`, `ios/docs/releasing.md`, `ios/docs/verification.md`, `ios/ci_scripts/ci_post_clone.sh`, `ios/HEXMobile/Info.plist`.
- Speech/audio/models: `ios/HEXMobile/SpeechEngineChoice.swift`, `AppleSpeechTranscriber.swift`, `OnDeviceSpeechTranscriber.swift`, `ParakeetTranscriber.swift`, `ParakeetUltraDownload.swift`, `KeyboardParakeetDownload.swift`, `CohereNanoDownload.swift`, `AudioBackend.swift`, `DictationController.swift`, `LiveActivityCoordinator.swift`; `ios/HEXShared/SpeechModelStore.swift`; `ios/HEXActivity/HexActivityAttributes.swift`; `ios/docs/dictation.md`, `ios/docs/acknowledgements.md`.
- Meetings/notes/chapters/speakers (desktop docs): `docs/streams.md`, `docs/cli.md`, `docs/transcript-cli.md`, `docs/windows.md`, `docs/releases/2.2.0.md`, `docs/releases/3.6.0.md`, `docs/releases/3.8.0.md`, `site/public/docs/admin.md`.
- Design: `site/src/styles.css`, `site/src/glow.ts`, `site/src/App.tsx`, `site/src/shout/main.js`, `site/src/shout/gpu.js`, `site/src/shout/canvas2d.js`, `site/src/shout/arrival.js`; `ios/HEXShared/HexTheme.swift`, `ios/HEXShared/DotScope.swift`, `ios/HEXShared/FullKeyboard/KeyboardTheme.swift`, `ios/HEXMobile/SettingsComponents.swift`, `ios/HEXMobile/ContentView.swift`, `ios/HEXMobile/OnboardingPieces.swift`; `docs/design-system.md`; `design/capture_capsule.sigil`.
- CI workflows (remote tree via `git show`/`git ls-tree`, not checked out — **unverified** as local files): `.github/workflows/release-ios.yml`, `.github/workflows/compile.yml`.
- Live site referenced by the brief: https://anoma.ly/hex/ (content matched against `site/` source above; the page itself was not scraped — **unverified** independently of the repo).

**Explicitly unverified:** desktop meeting code (`src/meeting/*`, not in sparse checkout); `app/AppIcon.icon`; Inter font licence in-tree; per-file licence headers in Swift sources; Hex cleanup-tagger weight reuse terms; on-device latency/battery figures quoted in Hex docs (simulator/Mac measurements, re-measure for Iconiq); all Iconiq §3–§4 proposals (design intent, not tested).
