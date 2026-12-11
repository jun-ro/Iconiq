# 01 — On-device speech-to-text for live lectures (iPhone)

Research date: 2026-12-10. Search tool used: Firecrawl MCP (`firecrawl_search` / `firecrawl_scrape`),
supplemented by direct fetches of raw GitHub / Hugging Face / Apple Developer pages.
Figures that could not be verified in a primary source are marked **unverified**.
Most vendor benchmarks below were run on Macs (Apple M2 / M5 Pro), **not** on a named iPhone —
no primary source with an iPhone-chip benchmark was found for any candidate, so iPhone speed and
peak RAM are unverified throughout unless stated otherwise.

## Recommendation

**Primary:** FluidAudio (Swift, CoreML) + NVIDIA **Nemotron Speech Streaming EN 0.6B**, 560 ms tier
(`NemotronChunkSize.ms560`), on iOS 17+. It is genuinely cache-aware streaming (not VAD-chunked),
defaults to `.cpuAndNeuralEngine` (ANE, not GPU — see Background section), and has the best
verified accuracy/latency trade-off of the true-streaming options: 2.12% WER on LibriSpeech
test-clean (FluidInference HF card, Apple M2, 100 files, RTFx 8.5×) / 2.28% in FluidAudio's own
current docs (M5 Pro, 100 files, RTFx 42.1×) — the two numbers differ and neither is on iPhone.
Download is ~600 MB per tier variant (on-demand, not bundled, so the app binary stays small).
For non-English lectures use the same runtime's multilingual manager (see table).

**Fallback:** Apple **SpeechAnalyzer / SpeechTranscriber** (iOS 26+), used where
`SpeechTranscriber.isAvailable` is true and the lecture locale is in `supportedLocales`.
It costs zero download and (per WWDC25) zero in-app memory because the model runs outside the
app process in system storage — the lightest option by far — but it is iOS 26+/hardware-gated,
its locale list and WER are unpublished by Apple (unverified), and the system can change the
model under you. Do not ship it as the only engine.

Everything else loses on at least one hard requirement for 1–3 h live lectures: Whisper stacks
(WhisperKit / whisper.cpp) are chunked-VAD, not true streaming, and large variants are
626 MB–1.5 GiB with high RAM/battery cost; Moonshine is the lightest true-streaming CPU option
but is pre-1.0 on iOS (v0.1.6), runs ONNX on CPU (no ANE), and is less accurate than Nemotron
on comparable English tests; Parakeet EOU is true streaming but materially less accurate
(4.87% WER at 320 ms vs Nemotron's ~2.1–2.3%).

## Comparison table

Latency = algorithmic chunk/front-end latency where published; end-to-end iPhone latency is
unverified for every row. RAM is unverified for every row except Apple (runs outside app memory).

| Model (exact) + runtime | Released | Languages | WER (benchmark, device) | Streaming? | Latency | Download size | Min iOS | License | Swift package + latest tag | Word timestamps | Background / screen locked |
|---|---|---|---|---|---|---|---|---|---|---|---|
| **NVIDIA Nemotron Speech Streaming EN 0.6B** (`nvidia/nemotron-speech-streaming-en-0.6b`), CoreML int8 via FluidAudio `StreamingNemotronAsrManager` | 2026-03-13 (HF/build.nvidia.com); older checkpoint 2026-01-05 | English only | 560 ms: **2.12%** LibriSpeech test-clean (HF card, M2, 100 files, RTFx 8.5×); 1120 ms: 1.99% (RTFx 9.6×). FluidAudio docs (M5 Pro, 100 files): 560 ms 2.28% / 42.1×, 1120 ms 2.28% / 65.0×, 2240 ms 2.46% / 93.6× | **True** cache-aware RNNT streaming, encoder cache carried across chunks | Chunk = 560 ms tier (floor; end-to-end on iPhone unverified) | ~600 MB/variant (encoder_int8 ~564 MB + decoder ~28 MB + joint ~7 MB + tokenizer) | iOS 17 (FluidAudio Package.swift) | NVIDIA Open Model License | `https://github.com/FluidInference/FluidAudio.git` **v0.18.6** (2026-12-08) | Per-token timings via `finishWithTokenTimings()`; group by SentencePiece word-boundary marker to derive words (source-documented, not ready-made word objects) | Default config `.cpuAndNeuralEngine` (ANE) — avoids GPU; screen-locked 3 h run **unverified**, must test on device. Needs `audio` background mode |
| **NVIDIA Nemotron 3.5 ASR Streaming Multilingual 0.6B** (`nvidia/Nemotron-3.5-ASR-Streaming-Multilingual-0.6b`), CoreML via FluidAudio `StreamingNemotronMultilingualAsrManager` | 2026-06-04 | 40 language-locales; 32 transcription-ready out of the box, rest adaptation-ready (need fine-tuning) | FLEURS WER/CER tables on model card; average figure **unverified** (image/graph form in card). FluidAudio port currently exposes en/es/fr/it/pt/de/zh/ja + `auto` detect | **True** cache-aware streaming, language-ID prompt, optional auto language tagging | Configurable chunks (80 ms–4480 ms tiers in FluidAudio port; 2240 ms recommended there) | **Unverified** (same 0.6B class; do not assume EN tier's 600 MB) | iOS 17 (FluidAudio) | OpenMDW-1.1 | Same FluidAudio URL, v0.18.6 | **Unverified** for multilingual manager (EN manager has token timings, above) | Same CoreML/ANE considerations as EN row; **unverified** locked-screen |
| **NVIDIA Parakeet EOU 120M** (`nvidia/parakeet-realtime-eou-120m-v1` → `FluidInference/parakeet-realtime-eou-120m-coreml`), FluidAudio `StreamingEouAsrManager` | **Unverified** (pre-dates FluidAudio streaming docs; HF card gives no date in fetched text) | English only | 320 ms: **4.87%**, 160 ms: **8.29%** LibriSpeech test-clean, full 2,620 files (HF card, M2; RTFx 12.48× / 4.78×) | **True** streaming with end-of-utterance detection | 160 / 320 / 1280 ms variants | **Unverified** (120M params ≠ a verified byte size) | iOS 17 (FluidAudio) | NVIDIA Open Model License | FluidAudio v0.18.6 (above) | **Unverified** | CoreML/ANE as FluidAudio default; **unverified** locked-screen |
| **NVIDIA Parakeet TDT 0.6B v3** (`nvidia/parakeet-tdt-0.6b-v3`), CoreML via FluidAudio `SlidingWindowAsrManager` | 2025-08 | 25 European languages (+ Japanese in FluidAudio's wider TDT grouping); NVIDIA eval note says 24 languages excl. Latvian — treat exact count as FluidAudio's 25 | LibriSpeech test-clean **2.27%** (FluidAudio comparison vs Parakeet Ultra 2.13%; Ultra is a post-training of v3, same API); NVIDIA self-report ~1.93% via secondary reproduction — **device for FluidAudio figure unverified in fetched docs** | No — batch/sliding-window: ~15 s overlapped chunks stitched (near-real-time, first text delayed until a window completes) | Window-scale (seconds), not chunk-streaming | **Unverified** for CoreML build (third-party manifest totals ~483 MB — unverified) | iOS 17 (FluidAudio); Parakeet Ultra variant iOS 17+, Redux/Phonon iOS 18+ | CC-BY-4.0 | FluidAudio v0.18.6 | **Yes** — word- and segment-level timestamps are a headline model feature (NVIDIA card) | Sliding-window CoreML on ANE; **unverified** locked-screen; chunked design also delays live notes |
| **Parakeet Unified / Nemotron Unified ASR 0.6B** (newer, in FluidAudio; `StreamingUnifiedAsrManager`) | 2026 (exact date **unverified**) | EN (Parakeet Unified) / 25 European (Nemotron Unified) | Streaming: **2.21% avg WER** LibriSpeech test-clean (FluidAudio docs, device unverified). Batch int8: 2.15% / 123× RTFx (M5 Pro) | Streaming export exists but is **stateless re-encode** of `[left\|chunk\|right]` per step, not cache-aware | Default bundle 2.08 s latency (70_13_13); 1.12 s / 0.56 s bundles exist | **Unverified** | iOS 17+ (fp16 encoder on iOS; int8 encoder **fails to load on A16 / iPhone 14 Pro** per FluidAudio issue #828 — other A-chips unverified) | **Unverified** per-checkpoint (check HF card before shipping) | FluidAudio v0.18.6 | **Unverified** | CoreML; A16 int8 failure is a concrete device risk; locked-screen unverified |
| **Cohere Transcribe 2.0 Nano** (450M) via FluidAudio `CoherePipeline` (newest 2026 find in FluidAudio v0.18.6) | 2026-12-08 (FluidAudio v0.18.6 release) | 14 languages (en/fr/de/es/it/pt/nl/pl/el/ar/ja/zh/ko/vi), language auto-detect, verbatim/clean modes | No WER in release notes; "token-identical to transformers on 26/28 upstream clips" (parity, not WER) — WER **unverified** | No — batch, hard 35 s windows | ~70 ms per 35 s window on ANE (release notes; chip unverified) | INT8 encoder 345 MB + FP16 decoder 160 MB (~505 MB) | **Unverified** for this checkpoint (sibling Cohere 03-2026 INT8 is iOS 18+) | **Unverified** (check Cohere HF card) | FluidAudio v0.18.6 | Yes, optionally: alignment-head `wordTimings` on 10 ms grid (+51/81 MB FP32 heads) | CoreML ANE decoder; batch windows suit background poorly for *live* notes; unverified locked-screen |
| **Apple SpeechTranscriber** (SpeechAnalyzer framework; system model, no public model name/version) | WWDC25, iOS 26 (2025-09) | Limited set, downloadable per-locale via AssetInventory; exact 2026 locale list **unverified** — check `SpeechTranscriber.supportedLocales` at runtime (empty array = unsupported device) | **Unverified** — Apple publishes no WER | **True** streaming: volatile (partial) results then finalized results, via `AsyncSequence` | "Low latency" (Apple, unquantified); numeric iPhone latency **unverified** | **0 bytes in app**; model held in system storage, shared across apps, auto-updated by OS | **iOS 26+** only; hardware-gated (`isAvailable`) | Proprietary system framework (no model license to grant) | None — system framework `Speech` | Yes — attributed/word-timed result attributes are part of the SpeechAnalyzer API surface (exact option names: check SDK docs at integration) | Best candidate: model "operates outside of your application's memory space" (WWDC25). Still needs `audio` background mode to keep feeding buffers; 3 h locked-screen behaviour **unverified** |
| **OpenAI Whisper large-v3-turbo** (809M) / **small.en** via WhisperKit → Argmax OSS (`AudioStreamTranscriber`) | Whisper turbo: 2024-10-01. Package: v1.0.0 2026-05-01 (repo renamed `argmaxinc/argmax-oss-swift`), **v1.1.1 2026-10-08** latest | 99 languages (multilingual model); `.en` variants English-only | WhisperKit paper (arXiv:2507.10860): 2.2% WER at 0.46 s latency — **dataset unverified** in fetched abstract. Do not compare directly with LibriSpeech rows above | **No** — VAD-segmented chunks with confirmed/unconfirmed segments; encoder sees 30 s windows. "Streaming" = mic streaming into repeated chunk transcription | 0.46 s claimed (paper, above); iPhone end-to-end unverified | large-v3 CoreML folder `large-v3-v20240930_626MB` (~626 MB, from README CLI example); ggml sizes in whisper.cpp row. small.en **unverified** byte size in CoreML form | iOS 16 (Package.swift) | MIT (model + WhisperKit code) | `https://github.com/argmaxinc/argmax-oss-swift.git` **v1.1.1** | Yes — WhisperKit `TranscriptionSegment`/word-timing support exists in the API (verify exact `DecodingOptions` flag at integration; treat as unverified here) | CoreML may schedule on GPU (`MLComputeUnits.all`) — GPU use in background is the risky path (see Background); `AudioStreamTranscriber` has no true-streaming encoder cache. Locked-screen unverified |
| **OpenAI Whisper large-v3-turbo-q5_0 / small / base** via whisper.cpp (GGML, CPU+Metal) | Model 2024-10-01; runtime **v1.9.6, 2026-11-23** latest | 99 languages (multilingual); `.en` English-only | Same Whisper weights as above; no separate verified WER for ggml builds in fetched primary sources — **unverified** | **No** — segment transcription (`whisper_full`), 30 s windows | **Unverified** on iPhone | large-v3-turbo-q5_0 **547 MiB**; large-v3-turbo 1.5 GiB; small 466 MiB; small.en 466 MiB; base.en 142 MiB; tiny.en 75 MiB (whisper.cpp models README, verified) | **Unverified** (C++ build; no official SwiftPM package found) | MIT | No official Swift package; `https://github.com/ggml-org/whisper.cpp` tag **v1.9.6** | Yes via token/segment timestamps + DTW alignment in whisper.cpp API | Metal GPU backend is the background-risk path; CPU fallback while locked is possible in principle but speed/battery unverified. You own the C++/Swift bridging and build |
| **Moonshine Voice streaming Tiny 34M / Small 123M / Medium 245M** (`moonshine-ai/moonshine-streaming-*`), ONNX Runtime via Moonshine Swift XCFramework | Moonshine v2 paper Feb 2026 (arXiv:2602.12241); Swift runtime latest **v0.1.6, 2026-11-06** | EN (Tiny/Small/Medium) + ES/DE/JA/ZH/KO/VI/AR/TL/UK smaller models (10 STT languages per README) | Open ASR Leaderboard **average** (8 datasets, float ref): Medium **6.65%**, Small **7.84%**, Tiny **12.00%**. LibriSpeech test-clean shipped-quantized (whole-utterance, VAD off): Medium 2.17%, Small 2.61%, Tiny 4.83% — different benchmark, do not mix with row above | **True** streaming (sliding-window/no-positional-embedding encoder designed for it) | iOS latency test budgets in repo: Tiny <250 ms, Small <750 ms, Medium <1400 ms average (test thresholds, device **unverified**) | **Unverified** (param counts only in primary docs fetched; Tiny is marketed as ~26 MB in secondary sources — unverified) | iOS 15 (Swift Package.swift) | MIT for current streaming models all languages/sizes; legacy non-EN non-streaming models are non-commercial Community License — avoid those | `https://github.com/moonshine-ai/moonshine` (Swift binding in `language-bindings/swift/`; Package.swift on main references a *local* XCFramework path with remote v0.0.8 commented out — integration friction, see Risks) | **Unverified** | CPU/ONNX inference — no GPU-background restriction in principle; still needs `audio` background mode; thermal/battery over 3 h unverified |

### Reading the WER numbers

- LibriSpeech test-clean is clean read speech — lectures are far-field, reverberant and
  accented, so real lecture WER will be worse for every row. No candidate publishes a
  lecture-room benchmark in the primary sources fetched; Iconiq must measure its own.
- Moonshine's Open ASR Leaderboard *average* (8 datasets) is not comparable to a
  LibriSpeech-only number. Nemotron's 2.12% (HF/M2) vs 2.28% (FluidAudio docs/M5 Pro)
  discrepancy is unexplained in the sources — quote it as "~2.1–2.3% LibriSpeech test-clean".

## Background / screen-locked execution (applies to all rows)

1. **You must opt in**: add `audio` to `UIBackgroundModes` and configure `AVAudioSession`
   (`.playAndRecord`) — Apple docs: with this capability "your app's audio continues when
   people switch to another app or lock their iOS device."
2. **GPU is the risky compute unit in the background.** Apple's `MLComputeUnits` docs say to
   use `.cpuOnly` "if your app might run in the background." FluidAudio's Nemotron manager
   defaults to `.cpuAndNeuralEngine` precisely because the int8 encoder is ANE-targeted
   (routing int8 to GPU under `.all` is ~10× slower, per source comment). Prefer ANE
   configurations (Nemotron, Parakeet) over GPU/Metal ones (whisper.cpp Metal, WhisperKit
   `.all` scheduling) for locked-screen lectures.
3. **No primary source found** guarantees any third-party CoreML/ONNX pipeline runs
   continuously for 3 hours screen-locked on a specific iPhone. Treat locked-screen
   behaviour, thermal throttling and battery drain as **unverified** and gate the release
   on an on-device 3-hour test (see Risks). Apple SpeechTranscriber is the most plausible
   locked-screen candidate because the model runs in a system process, but that specific
   claim is also unverified.

## Integration notes — primary option (FluidAudio + Nemotron EN streaming)

Copied from FluidAudio **v0.18.6** source (`StreamingNemotronAsrManager.swift`, Package.swift).
Note: FluidAudio's own `Documentation/ASR/Nemotron.md` quick-start calls
`manager.loadModels(modelDir:)` — that signature does **not** exist in v0.18.6 source; the real
signatures are below. Trust the source, not that doc snippet.

Add the package (traits `[]` = ASR+VAD only, Swift 6.2+/Xcode 26+, shrinks the binary):

```swift
dependencies: [
    .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.6", traits: []),
]
```

Download (from Hugging Face, completeness-checked, into Application Support by default) and load.
Default tier is `.ms2240`; pass `.ms560` for the recommended latency/accuracy balance.
Default ML configuration is `.cpuAndNeuralEngine` (ANE) — do not override to `.all`:

```swift
import FluidAudio

public typealias NemotronPartialCallback = @Sendable (String) -> Void

public actor StreamingNemotronAsrManager {
    public init(
        configuration: MLModelConfiguration? = nil,
        requestedChunkSize: NemotronChunkSize? = nil
    )
    /// Downloads and loads Nemotron streaming models from Hugging Face if not cached locally.
    public func loadModels(
        to directory: URL? = nil,
        configuration: MLModelConfiguration? = nil,
        progressHandler: ProgressHandler? = nil
    ) async throws
    /// Load models from a directory containing encoder, decoder, joint, and tokenizer
    public func loadModels(from directory: URL) async throws
    public func setPartialCallback(_ callback: @escaping NemotronPartialCallback)
    /// Process audio and return partial transcript
    public func process(audioBuffer: AVAudioPCMBuffer) async throws -> String
    public func appendAudio(_ buffer: AVAudioPCMBuffer) throws
    /// Finish processing and return final transcript
    public func finish() async throws -> String
    public func finishWithTokenTimings() async throws -> (text: String, timings: [TokenTiming])
    public func getPartialTranscript() -> String
    public func reset() async
    public func cleanup() async
}
```

Live loop — the important gotcha: `process(audioBuffer:)` currently **returns `""`**; live text
arrives via the partial callback / `getPartialTranscript()`, and the final text only from
`finish()` / `finishWithTokenTimings()`:

```swift
let manager = StreamingNemotronAsrManager(requestedChunkSize: .ms560)
try await manager.loadModels(to: nil, configuration: nil, progressHandler: { progress in
    // progress 0...1 while ~600 MB downloads on first run
})
await manager.setPartialCallback { partial in
    // live (volatile) transcript update -> drive real-time notes
}
await manager.reset()  // start of lecture; clears encoder/decoder caches

// per mic tap buffer (AVAudioPCMBuffer; converter resamples to 16 kHz internally):
_ = try await manager.process(audioBuffer: buffer)
let volatile = await manager.getPartialTranscript()

// end of lecture -> final text + per-token timings for word timestamps / speaker attribution:
let (finalText, tokenTimings) = try await manager.finishWithTokenTimings()
await manager.reset()  // ready for the next lecture
```

Load-time behaviour worth knowing (v0.18.6 source): after loading, the manager probes the int8
encoder with non-zero input and throws `ASRError.encoderInstantiationFailed` if the ANE program
silently returns all zeros (a known iPadOS cold-start failure, issue #739) — surface this error
instead of showing an empty transcript. Cache with `ModelCache` completeness checks replaces
partial downloads rather than bricking permanently (issue #819).

Fallback sketch (Apple, iOS 26+): at runtime check `SpeechTranscriber.isAvailable` +
`supportedLocales`, install the locale via `AssetInventory`, create
`SpeechAnalyzer(modules: [SpeechTranscriber(locale:preset:)])`, feed `AVAudioPCMBuffer`s with
`analyzer.inputStream` / `finalizeAndFinishThroughEndOfInput()`, and consume volatile/finalized
results from its `AsyncSequence`. Verify exact signatures against the iOS 26 SDK headers at
integration time (WWDC25 sample code has drifted since the session, per multiple 2026 guides).

## Risks

- **No iPhone numbers exist in primary sources.** Every speed/RAM/battery figure above is Mac
  (M2/M5 Pro) or unverified. Before committing: 3-hour screen-locked run on the oldest supported
  iPhone measuring WER on Iconiq's own lecture recordings, peak RAM (`os_proc_available_memory`
  / Instruments), thermal state, and battery %/hour. The ~600 MB download and int8-encoder RAM
  footprint are the top threats to the "very lightweight" requirement — if they fail the budget,
  flip primary/fallback so Apple SpeechTranscriber leads on iOS 26+ devices.
- **Background execution is unproven for all third-party CoreML options** over 1–3 h locked
  sessions; ANE (`.cpuAndNeuralEngine`) is the principled choice but is not a guarantee.
  Also plan for interruptions (calls, Siri, route changes) and for the OS reclaiming the app.
- **Model-tier confusion:** FluidAudio defaults Nemotron to the 2240 ms tier (~1.1 s extra
  latency vs 560 ms, per docs). Pin `.ms560` explicitly. The 160/80 ms tiers collapse in
  accuracy (~10% / ~60% WER on HF card) — do not use them for lectures.
- **Doc/API drift:** FluidAudio's Nemotron.md quick-start uses a non-existent `loadModels(modelDir:)`
  signature; WhisperKit's repo moved (`argmaxinc/WhisperKit` → `argmaxinc/argmax-oss-swift`, v1.0.0
  2026-05-01) so old import snippets may break; Moonshine's Swift Package.swift on main points at a
  local XCFramework with the remote URL commented out at an old v0.0.8. Pin exact tags
  (FluidAudio v0.18.6, Argmax v1.1.1, Moonshine v0.1.6) and compile against those.
- **Licensing varies per checkpoint:** Nemotron EN/EOU = NVIDIA Open Model License (commercial
  use permitted, terms apply); Nemotron 3.5 multilingual = OpenMDW-1.1; Parakeet TDT v3 =
  CC-BY-4.0; Moonshine legacy non-EN models are non-commercial (avoid); Whisper = MIT.
  Parakeet Unified / Cohere checkpoint licenses were unverified here — check each HF card
  before shipping. FluidAudio code itself is Apache-2.0.
- **Hardware landmines:** Parakeet Unified int8 encoder fails on A16 (iPhone 14 Pro);
  Nemotron v1 encoder silently falls back to CPU on M2-class Neural Engines without the v2
  rewrite (FluidAudio ships `encoder_int8_v2` by default in `loadModels(to:)` — another reason
  to use the auto-download path, not a hand-copied directory).
- **Apple fallback opacity:** SpeechTranscriber's model is system-managed and auto-updated;
  accuracy can change between iOS releases with no pinning possible, and unsupported
  devices/locales fail silently unless you check `isAvailable`/`supportedLocales`.
- **Chosen-speaker focus is out of scope here:** none of these ASR options diarizes by itself
  in the configurations above (FluidAudio has separate diarizers — Sortformer/Pyannote/
  Nemotron-3 — and WhisperKit pairs with SpeakerKit, each adding RAM/download cost that must
  be budgeted separately; the Nemotron token timings above are the hook for attribution).

## Sources

- FluidAudio repo, docs and v0.18.6 source: https://github.com/FluidInference/FluidAudio ·
  https://github.com/FluidInference/FluidAudio/blob/main/Documentation/Models.md ·
  https://raw.githubusercontent.com/FluidInference/FluidAudio/v0.18.6/Sources/FluidAudio/ASR/Parakeet/Streaming/Nemotron/StreamingNemotronAsrManager.swift ·
  https://raw.githubusercontent.com/FluidInference/FluidAudio/v0.18.6/Documentation/ASR/Nemotron.md ·
  release v0.18.6 (2026-12-08): https://github.com/FluidInference/FluidAudio/releases/tag/v0.18.6
- Nemotron Speech Streaming EN 0.6B (2026-03-13, NVIDIA Open Model License):
  https://huggingface.co/nvidia/nemotron-speech-streaming-en-0.6b
- Nemotron CoreML conversion + LibriSpeech benchmarks (M2):
  https://huggingface.co/FluidInference/nemotron-speech-streaming-en-0.6b-coreml
- Nemotron 3.5 ASR Streaming Multilingual 0.6B (2026-06-04, OpenMDW-1.1, 40 locales / 32 ready):
  https://huggingface.co/nvidia/nemotron-3.5-asr-streaming-0.6b
- Parakeet EOU CoreML benchmarks: https://huggingface.co/FluidInference/parakeet-realtime-eou-120m-coreml
- Parakeet TDT 0.6B v3 (2025-08, CC-BY-4.0, word timestamps): https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3
- Apple SpeechAnalyzer / SpeechTranscriber (WWDC25): https://developer.apple.com/videos/play/wwdc2025/277 ·
  https://developer.apple.com/documentation/speech/speechtranscriber ·
  https://developer.apple.com/documentation/speech/speechtranscriber/supportedlocales
- Apple background audio + CoreML compute units:
  https://developer.apple.com/documentation/avfoundation/configuring-your-app-for-media-playback ·
  https://developer.apple.com/documentation/coreml/mlcomputeunits
- Argmax OSS / WhisperKit (v1.1.1, 2026-10-08, iOS 16+, MIT): https://github.com/argmaxinc/argmax-oss-swift ·
  https://github.com/argmaxinc/argmax-oss-swift/releases/tag/v1.1.1 ·
  WhisperKit paper: https://arxiv.org/html/2507.10860v1
- whisper.cpp (v1.9.6, 2026-11-23; verified ggml model sizes): https://github.com/ggml-org/whisper.cpp ·
  https://raw.githubusercontent.com/ggml-org/whisper.cpp/v1.9.6/models/README.md ·
  Whisper large-v3-turbo (2024-10-01, MIT): https://huggingface.co/openai/whisper-large-v3-turbo
- Moonshine Voice (v0.1.6, 2026-11-06; MIT streaming models; accuracy methodology):
  https://github.com/moonshine-ai/moonshine ·
  https://raw.githubusercontent.com/moonshine-ai/moonshine/main/docs/models/accuracy.md ·
  https://raw.githubusercontent.com/moonshine-ai/moonshine/main/docs/models/available-models.md ·
  https://raw.githubusercontent.com/moonshine-ai/moonshine/main/language-bindings/swift/Package.swift
