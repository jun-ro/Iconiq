# Iconiq research 02 — Singling out one voice, live, on iPhone

Date: 2026-12-10. Search method: Firecrawl MCP search/scrape first (keyless tier rate-limited
after the initial batches), then direct fetches of primary sources (GitHub raw/API, Hugging Face
API/model cards, Apple Developer Documentation) and web search. Every figure below comes from a
primary source unless marked **unverified**. DER numbers from different harnesses/protocols are
not comparable — the protocol is named wherever the source named it.

## Recommendation (read this first)

**v1: Level A + Level B, no Level C. Diarize live with FluidAudio's Nemotron-3-Diarization
CoreML model, name the lecturer's slot with a persistent CAM++ voice embedding, and focus/emphasise
by filtering word timestamps — nobody needs separated audio.**

- Live diarization: **FluidAudio** (Swift package `https://github.com/FluidInference/FluidAudio.git`,
  latest tag verified **v0.18.6**, 2026-12-08, Apache-2.0 code, iOS 17+) →
  `Nemotron3Diarizer` with preset **`fast32-split-w8a8`** (NVIDIA Nemotron-3-Diarization,
  OpenMDW-1.1). 8 speakers, streaming, 10 ms frame output, 2.88 s input-buffer latency,
  **95 MB** weights + 2 MB projection asset downloaded on first use (not in the IPA).
  Measured by FluidInference on Apple M5 Pro (AMI Test headset-mix, forced-alignment refs,
  collar 0, overlap scored): **DER 9.76%** for `fast32-split-w8a8`, 9.53% for the fp16
  `fast32` (190 MB). NVIDIA's own card (GPU): AMI Test SDM DER 12.80% at 1.04 s latency,
  11.14% at 30.4 s.
- Enrolled lecturer: FluidAudio's **`CampPlusEmbedder`** (CAM++, 192-d L2-normalised embeddings,
  beta conversion). Enrol once from 5–15 s of lecturer speech, store the 192-float vector on
  device, match live diarization slots to it by cosine similarity (algorithm + thresholds below).
  Slot identification is Iconiq glue code — FluidAudio exposes the embedder, not a ready-made
  "name this slot" API for Nemotron-3 (checked: `Nemotron3Diarizer.swift` has no enrolment method).
- Word attribution: one shared sample clock. ASR word timings + 10 ms diarization probabilities →
  per-word argmax speaker slot (thresholds below). "Focus on lecturer" = highlight that slot's
  words live and send only those words to the notes LLM.
- True target-speaker extraction (Level C) is **not practical for Iconiq v1**: the only CoreML
  TSE conversion found is a community, non-causal, licence-unclear BSRNN (56 MB, no Swift
  package, no iPhone numbers). Details in §C.
- Mic: built-in mic, mono 16 kHz downmix for the models. Try `.cardioid` polar pattern aimed at
  the lecturer; do **not** enable voice processing by default (it is tuned for a near-mouth
  VoIP user, not a far-field lecturer — see §Mic).

If 95 MB on-device download or the 2.88 s label lag is unacceptable, the documented fallbacks are:
`fast` preset (1.04 s latency, 190 MB, AMI DER 10.07% on M5 Pro) for live, or LS-EEND (44.6 MB,
10 speakers, much worse DER) — see comparison table.

## Comparison table

All sizes are CoreML bundle weight sizes summed from the Hugging Face file tree on 2026-12-10,
unless the source itself states a size. "iPhone speed" is **unverified** for every diarization
option except where a source name a device; most published speeds are Mac (M2/M4/M5) numbers and
must not be read as iPhone battery/thermal numbers.

| Option (level) | Streaming? | Max speakers | DER (benchmark + protocol) | Model size | Speed evidence | Min iOS | Model licence / code licence | Swift package + latest tag |
|---|---|---|---|---|---|---|---|---|
| **Nemotron-3-Diarization via FluidAudio** (A) `fast32-split-w8a8` | Yes, 2.88 s buffer latency | 8 | **9.76%** AMI Test headset-mix, collar 0, overlap scored, M5 Pro (FluidInference `BENCHMARKS.md`). NVIDIA card: AMI SDM 12.80% @1.04 s; DIHARD-III full 13.18% @1.04 s; AliMeeting far 10.80% @1.04 s | 99.2 MB bundle (~95 MB reported) + 2 MB `pre_encode_proj_t.bin` + 2 KB silence emb. | M5 Pro wall RTFx 185× (split) / 179× (`fast32`), 31× (`low`, 1.04 s). **iPhone speed unverified.** Split graph is 100% ANE-resident, documented as "the iOS pick" | 17 (FluidAudio `Package.swift`) | OpenMDW-1.1 / Apache-2.0 | `https://github.com/FluidInference/FluidAudio.git` `from: "0.18.6"` |
| Nemotron-3 `low` / `fast` presets (A) | Yes, 1.04 s | 8 | Fluid (M5 Pro, AMI-H): `low` 9.75%, `fast` 10.07%. NVIDIA card DIHARD-III full 13.18% @1.04 s | 199 MB (190 MB reported) | M5 Pro RTFx 31× (`low`) / 44× (`fast`). iPhone unverified | 17 | OpenMDW-1.1 / Apache-2.0 | same |
| Streaming Sortformer v2.1 via FluidAudio (A) | Yes, 1.04 s (`default`/`balancedV2_1`) or 30.4 s (`highContextV2_1`) | 4 (hard) | NVIDIA card: AMI SDM 20.57% @1.04 s, 17.80% @30.4 s (forced-alignment refs); DIHARD-III ≤4spk 15.09% @1.04 s. FluidAudio on M2: AMI SDM avg DER 31.7% (their harness, NVIDIA high-latency config) — **protocols differ, do not mix** | fp16 low-latency bundle 246 MB; palettized 6-bit 99.6 MB (HF tree sums) | M2 RTFx ~127× (high-latency config). iPhone unverified | 17 | Upstream NVIDIA Open Model License; FluidHF repo card says CC-BY-4.0 — **licence discrepancy, verify before shipping** / Apache-2.0 | same as above |
| LS-EEND via FluidAudio (A) | Yes, 100–500 ms steps, 900 ms warm-up (FluidAudio docs) | 10 (docs) | FluidAudio harness, AMI SDM, `.ami` variant step-500 ms, M4 Max CPU-only: avg DER **20.7%**. No NVIDIA-card-style table in sources fetched | 44.6 MB per variant bundle (AMI/CALLHOME/DIHARD variants are separate downloads) | M4 Max RTFx ~74× (CPU only, so iPhone likely slower per-watt). iPhone unverified | 17 | MIT (HF card `FluidInference/ls-eend-coreml`) / Apache-2.0 | same as above |
| Pyannote community-1 via FluidAudio **offline** pipeline (A, post-session) | No (whole-buffer/file). FluidAudio also has an online pyannote-3.1 `DiarizerManager`, documented as the slowest/most compute-heavy streaming option | No fixed cap (auto-detect; `numberOfSpeakers`/min/max options) | Pyannote published (no collar, overlap scored): AMI IHM **17.0%**, AMI SDM **19.9%**, VoxConverse 11.2%, CALLHOME 26.7%, DIHARD-3 20.2%. FluidAudio re-measure (AMI headset, pyannote protocol): 20.3% at CLI defaults, 18.3% at step-ratio 0.1 — different scorer settings, see their `Benchmarks.md` caveats | Segmentation 6.0 MB + WeSpeaker embedding 13.5 MB = ~19.5 MB | FluidAudio M5 Pro: AMI avg RTFx ~323× (exclusive mode, their scorer). iPhone unverified | 17 | CC-BY-4.0 (`scoped-cc-by-4.0` on Fluid HF repo) / Apache-2.0 | same as above |
| Pyannote community-1 via **Argmax SpeakerKit** (A) | No — `diarize(audioArray:)` takes a complete buffer; no streaming API in the OSS package (real-time speaker transcription is their paid Pro SDK) | Auto-detect / `numberOfSpeakers: nil` auto | Same community-1 models as above (published DERs apply); Argmax OpenBench (M2 Ultra) lists Argmax community-1 DERs, e.g. DIHARD-III 0.13, VoxConverse 0.11, AISHELL-4 0.12 (their forced-alignment AMI refs differ from pyannote's) | Argmax blog: "~10 MB total". HF tree (W8A16 set): segmenter 5.8 MB + embedder 6.7 MB + preprocessor 2.2 MB + PLDA projector 0.2 MB ≈ **14.8 MB** | Argmax blog (2025-03): diarizes ~4 min audio in ~1 s "on an iPhone" (chip not named in the post — **unverified detail**). OpenBench speed factors are M2 Ultra, not iPhone | 16 (`Package.swift` `.iOS(.v16)`; README text says iOS 16+) | CC-BY-4.0 (model repo card) / MIT | `https://github.com/argmaxinc/argmax-oss-swift.git` latest tag **v1.1.1** (2026-10-08). README example still says `from: "0.9.0"` — stale |
| **CAM++ embedder via FluidAudio** (B) | N/A (utterance embedding) | N/A (1-to-many matching is app code) | Speaker verification, not DER: AISHELL-1 EER **0.48%** (v1, clean read Mandarin); AMI headset segments 3–8 s: EER 2.85% within-meeting / 3.55% across meetings (`_v2`). Same-speaker cosine mean 0.805, different-speaker mean 0.256 (AISHELL-1, v1) | v1: 13.9 MB + 1.8 MB preprocessor. `_v2`: 27.7 MB + 0.9 MB. **Beta** — "API, model artifacts, and accuracy may change" (source comment) | M5 Pro only in sources. iPhone unverified | 17 | Upstream FunASR/3D-Speaker terms (HF card: `campplus-upstream`, licence link to FunASR repo — verify) / Apache-2.0 | same FluidAudio package |
| WeSpeaker embeddings inside FluidAudio offline pipeline (B) | N/A | N/A | Component of community-1 DERs above | Included in the 13.5 MB embedding bundle above | — | 17 | CC-BY-4.0 scoped (see above) | same; `OfflineDiarizerManager.embedSpans(audioSource:spans:)` returns 256-d embeddings per span (raw, cosine-comparable to `speakerDatabase` values) |
| sherpa-onnx diarization (A+B) | **Offline only** (`SherpaOnnxOfflineSpeakerDiarizationWrapper.process(samples:)`) | `numClusters` you set (`sherpaOnnxFastClusteringConfig(numClusters:)`) | **Unverified** — no DER table in the docs fetched | Segmentation tarball 7.0 MB (`sherpa-onnx-pyannote-segmentation-3-0`); embeddings are separate downloads, e.g. CAM++ ONNX 29.6 MB, ERes2Net-base 39.6 MB, ResNet34 26.5 MB (GitHub release asset sizes) | Unverified on iPhone. ONNX Runtime CPU (CoreML EP support for diarization models unverified) | Unverified (arm64 XCFramework; no official SPM product verified in sources fetched — distribution is a downloaded XCFramework + example Swift files) | Code Apache-2.0; per-model terms vary (pyannote segmentation / 3D-Speaker / NeMo) — check each model file | No SPM tag to pin. Latest release **v2.0.4** (2026-12-09) is an XCFramework, not a Swift package |
| Picovoice **Falcon** (A) | No — batch engine ("does not support real-time diarization out of the box") | Unlimited (vendor claim) | Vendor claim: DER 10% vs pyannote 9%, JER 20% on *their* unnamed benchmark (**unverified dataset**). Independent: Argmax SDBench (Interspeech 2025) found Falcon had the *highest* DER of the systems benchmarked on CALLHOME + AMI-IHM (only 2 datasets, free-tier limits) | **Unverified** (proprietary `.pv` model; vendor claims 0.1 GB memory vs 1.5 GB pyannote) | CPU-only vendor claim; no iPhone numbers in sources fetched | 16.0+ (docs) | Proprietary commercial (AccessKey, plan-gated; Free plan is non-commercial per pricing coverage) / proprietary SDK | `https://github.com/Picovoice/falcon.git` latest tag **v2.0** |
| Picovoice **Bluebird** (A, 2026) | Yes — vendor claims labels <250 ms after a new speaker starts | Unlimited (vendor claim) | **Unverified** — no DER table, model size, or public repo found in this search; product page marks it BETA, enterprise sales | Unverified | Unverified | Unverified (iOS listed as supported) | Proprietary | No public Swift package URL verified |
| Picovoice **Eagle** (B) | Frame-by-frame recognition scores (real-time capable) | Unlimited enrolled profiles (vendor claim) | **Unverified** — no EER/false-accept figures in sources fetched | Profile is a small local file (exact bytes unverified); engine size unverified | CPU-only vendor claim; enrolment "in seconds", "usually under 10 seconds" of natural speech (vendor docs) | 16.0+ (docs) | Proprietary commercial / proprietary SDK | `https://github.com/Picovoice/eagle.git` latest tag **v3.0** (2026-05-04). API: `EagleProfiler.enroll(pcm:)` → `export()` profile; `Eagle.process(pcm:speakerProfiles:)` → per-profile scores |
| **REAL-TSE BSRNN CoreML** (C) — community conversion `ferdinandl007/REAL-TSE-BSRNN-CoreML` | No — non-causal 8 s separator window (`BSRNNSeparator8s`) | 1 enrolled target | Not DER. On one synthetic 33 s clip (equal-level German interference): SI-SDR −0.42 → 10.26 dB, Parakeet WER 57.8% → 2.0%. REAL-TSE challenge (2026) found TSE models trained on synthetic data degrade heavily on real conversational mixtures | Separator 43.9 MB + ECAPA embedding model 12.4 MB (FP16, HF tree) | M3 Max (not iPhone): extraction RTF 0.197, peak test-process RSS ~594 MB *including* the Parakeet test harness | Unverified | "Other": upstream checkpoint has no standalone licence; WeSep code Apache-2.0, data CC-BY terms — **redistribution rights unclear, do not ship without legal check** | None (raw `.mlmodelc` bundles, no Swift package) |
| VoiceFilter-Lite (C) | Yes in the paper (streaming, feature-domain) | 1 enrolled target | Paper (Interspeech 2020): ~25.1% WER improvement on additive overlapping speech (Google blog); adaptive suppression "almost no WER degradation on clean/noise, still large improvement on speech noise" | 2.2 MB int8 TFLite in the paper (256-node LSTM variant) | Pixel-class device of 2020; no iPhone figures | N/A | No public checkpoint or licence found in this search — **no usable CoreML/ONNX iOS model located** | None |
| SepFormer / SpeakerBeam-style TSE (C, research) | SepFormer as published: offline whole-utterance. SpeakerBeam: research systems, some streaming variants in papers only | 1 enrolled target | WSJ0-2Mix/Libri2Mix numbers in papers; REAL-TSE 2026 shows synthetic→real degradation (above) | SepFormer ~26 M params (**unverified** in this search's primary sources) | PyTorch/GPU research code; no iOS runtime found | — | SpeechBrain Apache-2.0 (code); checkpoints per-recipe | None for iOS |

**FluidAudio also ships Sortformer/LS-EEND enrolment APIs** worth knowing about: both
`SortformerDiarizer.enrollSpeaker(withAudio:sourceSampleRate:named:overwritingAssignedSpeakerName:)`
and the LS-EEND equivalent warm the live session with 5–15 s of a known speaker and keep the name
on a slot. FluidAudio's own integration notes rank Sortformer enrolment much stronger than LS-EEND
(LS-EEND scores saturate ~0.2–0.8 from its sigmoid-of-cosine head and can reject similar voices).
These enrolments are **per-session only** — no persistent embedding database. Nemotron-3 has no
equivalent API in the fetched source, which is why cross-session lecturer naming needs CAM++ (or
WeSpeaker) matching in Iconiq code.

## The exact algorithm to build

### Signal chain (one clock, three consumers)

```
AVAudioEngine input tap (48 kHz stereo/mono as delivered)
  → resample to 16 kHz mono Float32, append to ONE rolling buffer with an absolute sample counter
  → (1) streaming ASR (Iconiq's existing stream)        → word timings (startSec, endSec, text)
  → (2) Nemotron3Diarizer (appendAudio / processBufferedAudio) → [frames × 8] probs, 10 ms/frame
  → (3) Silero VAD (FluidAudio) → speechMask for gating + enrolment quality checks
Attribution joins (1) and (2) by absolute time. Nothing is joined by arrival order.
```

- Frame index = `sampleIndex / 160` at 16 kHz. Accumulate probabilities into a per-slot array
  indexed by absolute frame; never rebase indices when chunks arrive late.
- Diarization lags ASR by the preset latency (2.88 s for `fast32-split-w8a8`). Words whose
  `endSec` is beyond the last diarized frame stay in a "speaker pending" state and are attributed
  when the frames land (~3 s). The UI greys them as unlabelled, then colours them — it must not
  guess from arrival order.

### Live speaker slots → words

1. Append each `Nemotron3ChunkResult.probabilities` ([frames × 8], 10 ms/frame) to the timeline.
2. For each ASR word with span `[w0, w1]` seconds: compute each slot's mean probability over
   frames `[w0×100, w1×100]`.
3. Frame-activity threshold **0.5** — this is FluidAudio's own default in two places in source:
   `Nemotron3Diarizer.segments(probabilities:frameCount:numSpeakers:threshold:frameSeconds:minDurationSeconds:)`
   defaults `threshold: 0.5`, `minDurationSeconds: 0.2`; and `DiarizerTimelineConfig.default`
   uses onset/offset 0.5. Assign the word to the slot with the highest mean probability **if that
   mean ≥ 0.5**. If two or more slots have mean ≥ 0.5 over the word, mark the word `overlap`
   (visible in "all speakers" view, excluded from every single-speaker focus view — overlapping
   ASR text is usually garbled anyway). If no slot reaches 0.5, mark `unknown`.
4. Segments for display: `Nemotron3Diarizer.segments(...)` with the defaults above (0.5 threshold,
   0.2 s minimum duration — both from the source signature).
5. "Focus lecturer" toggle: words assigned to the lecturer slot render at full emphasis, all
   others dimmed/collapsed; the notes LLM receives **only** focused-slot words (full transcript
   still stored). Tapping any other slot in the speaker list re-focuses instantly — this is
   retroactive over the whole session, no audio processing needed.

### Enrolled lecturer (Level B)

Enrolment (5–15 s wall clock of lecturer speech):

1. Record with the same tap. Keep collecting **speech** (VAD-detected, ≥5 s accumulated speech,
   not just wall time) until 15 s max. This "≥5 s of actual speech" floor is Iconiq-proposed —
   **unverified** as a requirement; the sourced anchor is that FluidAudio's CAM++ `_v2` numbers
   were measured on 3–8 s single-speaker AMI segments, so embeddings from ≥3 s spans are the
   validated regime.
2. `let emb = try embedder.embed(audio: lecturerSamples)` — 192-d, L2-normalised (source).
   Split the enrolment into two halves and embed both: if `cosine(halfA, halfB) < 0.55`, prompt
   "voice unclear, move closer / re-record". **0.55 is Iconiq-proposed, unverified** — see threshold
   sourcing below.
3. Persist only the vector (192 × Float32 = 768 bytes) in file-protected storage with a display
   name and enrolment date. Never persist enrolment audio. Deleting the lecturer deletes the vector.

Live slot naming (runs in Iconiq code, ~every 5 s of new speech per unnamed slot):

1. For each diarization slot with at least **3 s** of non-overlap speech in the rolling buffer
   (validated regime for CAM++ `_v2`: 3–8 s segments), take up to 8 s of its longest clean span
   (probability ≥0.5 for that slot and <0.5 for all others) and embed it.
2. `score = CampPlusEmbedder.cosine(slotEmb, lecturerEmb)` (static func in source; embeddings are
   L2-normalised so cosine = dot product).
3. Name the slot "Lecturer" if `bestScore ≥ 0.55` **and** `bestScore − secondBestScore ≥ 0.08`,
   where second-best is the best other enrolled voice (or 0 if only the lecturer is enrolled,
   in which case the margin rule is vacuous — require ≥0.55 only).
4. Update: once named, fold later ≥3 s embeddings into the slot centroid (mean, re-normalise)
   and re-check; a slot whose centroid later falls below 0.45 against the lecturer is un-named
   and flagged for user review. **0.45/0.08/centroid rules are Iconiq-proposed and unverified.**

Threshold sourcing (what is verified vs proposed): FluidAudio's `Benchmarks.md` reports for
CAM++: AISHELL-1 same-speaker cosine mean **0.805**, different-speaker mean **0.256** (v1 model,
clean read Mandarin — easier than lectures), and AMI-segment EERs of 2.85%/3.55% (v2). No
published operating threshold was found in the fetched sources. 0.55 sits between the two AISHELL
means; it must be calibrated on Iconiq's own labelled lecture recordings before shipping. Note
the different threshold *kind* used by the clustering pipelines: FluidAudio/SpeakerKit AHC
clustering uses a Euclidean cut distance default of **0.6** (FluidAudio post-#801 semantics;
SpeakerKit `PyannoteDiarizationOptions.clusterDistanceThreshold` example value 0.6). For
L2-normalised vectors, distance 0.6 ⇔ cosine 0.82 — much stricter than 0.55, because clustering
must avoid false merges across *all* pairs, whereas 1-to-1 lecturer matching with a margin rule
has a different error trade-off. Do not copy 0.6-distance as a cosine threshold.

Alternative enrolment path if CAM++ beta status is a blocker: use the offline pipeline's
`embedSpans` (WeSpeaker, 256-d) post-session (§Integration) and name slots after the lecture;
live view then shows anonymous slots until the post-session pass. Eagle (Picovoice) is the
commercial alternative with a purpose-built enrol profiler, at licence cost and with unverified
accuracy figures.

### What not to build

- No TSE/separation in v1. Diarization labels + word filtering answer "focus on the lecturer" for
  notes/transcript purposes. TSE would only be needed to produce *clean lecturer audio* or to ASR
  through heavy overlap — and the usable iOS artefacts don't exist yet (§C).
- No ML voice-activity heuristics beyond the models above. Overlap words are labelled, not guessed.

## Integration notes (real APIs, copied from current source)

Package (FluidAudio v0.18.6, `Package.swift` platforms: iOS 17 / macOS 14):

```swift
dependencies: [
    .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.6")
]
```

Live Nemotron-3 diarization (signatures from `Nemotron3Models.swift`, `Nemotron3Diarizer.swift`,
`Nemotron3Types.swift`, and `Documentation/Diarization/Nemotron3.md` in the repo at v0.18.x):

```swift
import FluidAudio

// Preset from source: Nemotron3Config.preset(named: "fast32-split-w8a8")
//   chunkLen 32, chunkRightContext 4, fifoLen 40, spkcacheLen 264 → latency (32+4)×80ms = 2.88 s
let config = Nemotron3Config.preset(named: "fast32-split-w8a8")!
let models = try await Nemotron3Models.loadFromHuggingFace(config: config)   // downloads ~95 MB once
let diarizer = Nemotron3Diarizer(config: config, models: models)             // not thread-safe: one actor owns it

diarizer.reset()
for samples in microphoneSteps {            // 16 kHz mono Float32, any granularity
    diarizer.appendAudio(samples)
    for chunk in try diarizer.processBufferedAudio() {
        timeline.append(contentsOf: chunk.probabilities)   // [frames * 8], 10 ms per frame
    }
}
for chunk in try diarizer.finishStream() { timeline.append(contentsOf: chunk.probabilities) }

// Segments (static, from source):
let segs = Nemotron3Diarizer.segments(probabilities: probs, frameCount: frames)
// Nemotron3Segment { speakerIndex: Int, startSeconds: Float, endSeconds: Float }
```

Optional VAD gating (skips inference on non-speech chunks, preserves timeline):
`try diarizer.processComplete(audioSamples, speechMask: mask)` — documented in
`Nemotron3.md`; the streaming path above is the live equivalent (drive `appendAudio` only with
speech-padded audio or gate per chunk in Iconiq code).

1.04 s-latency alternative (same API, preset `.fast`): `Nemotron3Config.fast`
(chunk 9, right-context 4, FIFO 40). FluidAudio docs: split presets are "the iOS pick"
(100% ANE-resident, 95 MB); monolithic fp16 presets are 190 MB. **Which iPhone chips compile
the monolithic bundles for ANE is unverified** — the source notes monolithic v2 bundles
"compile for the ANE on M3-class chips"; test on target iPhones before choosing fp16.

Enrolled-speaker embedding (signatures from `CampPlusEmbedder.swift`):

```swift
public actor CampPlusEmbedder {
    public static let embeddingDim = 192
    public static func load(progressHandler: ProgressHandler? = nil) async throws -> CampPlusEmbedder
    public func embed(audioURL: URL) throws -> [Float]        // 16 kHz mono file
    public func embed(audio: [Float]) throws -> [Float]       // 16 kHz mono, [-1, 1]
    public nonisolated static func cosine(_ a: [Float], _ b: [Float]) -> Float
}
let embedder = try await CampPlusEmbedder.load()
let lecturerEmb = try embedder.embed(audio: lecturerSamples)   // [192], L2-normalised
let score = CampPlusEmbedder.cosine(slotEmb, lecturerEmb)
```

Within-session enrolment alternative (Sortformer only; FluidAudio `SortformerDiarizer.swift`):

```swift
public func enrollSpeaker(
    withAudio samples: [Float],
    sourceSampleRate: Double? = nil,
    named name: String? = nil,
    overwritingAssignedSpeakerName overwriteAssignedSpeakerName: Bool = true
) throws -> DiarizerSpeaker?
```

Minimum enrolment-audio duration for this API: **unverified** in the fetched docs.

Combining with a separate streaming ASR: FluidAudio's `Nemotron3.md` itself prescribes this
pattern — pair probabilities with `StreamingUnifiedAsrManager.consumeWordTimings()` and "pick,
per word, the speaker slot with the most activity over the word's span" (their words; the mean-
probability rule above is the same idea made exact). With Argmax OSS instead, SpeakerKit merges
offline diarization into WhisperKit output via `diarization.addSpeakerInfo(to: transcription)`
with `.subsegment` (default) / `.segment` strategies — but that path is file-based, not live.

Post-session correction (optional, recommended Phase 2): re-diarize the recorded lecture with
FluidAudio's offline pyannote community-1 pipeline (`OfflineDiarizerManager.prepareModels()` /
`process(audio:)` / `process(url)`), which exposes per-speaker embeddings in
`DiarizationResult.speakerDatabase`; use `embedSpans(audioSource:spans:)` (256-d WeSpeaker) to
name clusters against enrolments, then re-attribute every word. Expect the offline pass to
*disagree* with live Nemotron-3 slots on hard passages — decide one authoritative pass (offline)
for saved transcripts and keep live labels provisional in the UI.

SpeakerKit equivalent (if iOS 16 support is required — FluidAudio needs iOS 17):

```swift
import SpeakerKit
let speakerKit = try await SpeakerKit()                       // PyannoteConfig() defaults, HF download
let result = try await speakerKit.diarize(audioArray: audioArray)   // whole buffer only
print(result.speakerCount)
let options = PyannoteDiarizationOptions(
    numberOfSpeakers: 2,                // nil = automatic
    clusterDistanceThreshold: 0.6,
    useExclusiveReconciliation: false)
```

## §C — Target-speaker extraction / separation: what actually exists for iOS

- **VoiceFilter / VoiceFilter-Lite** (Google, Interspeech 2018/2020): the reference design —
  streaming, feature-domain masking conditioned on an enrolled d-vector, 2.2 MB int8 model in
  the paper. No public checkpoint, CoreML/ONNX conversion, or licence was found in this search.
  Treat as "reimplementable research", not a downloadable asset.
- **SpeakerBeam / SepFormer TSE** (SpeechBrain etc.): PyTorch research code, offline
  whole-utterance extraction. No iOS runtime/package found.
- **REAL-TSE BSRNN CoreML** (`ferdinandl007/REAL-TSE-BSRNN-CoreML`, community conversion):
  genuinely runnable CoreML today — ECAPA embedding model (12.4 MB) + BSRNN separator (43.9 MB),
  16 kHz, preserves timeline — but it is the **non-causal** 8 s variant, has no Swift package or
  streaming API, was measured on an M3 Max Mac (RTF 0.197) with a synthetic interference clip,
  and its upstream checkpoint licence is unclear ("other" on HF; upstream provides no standalone
  checkpoint licence). The upstream WeSep toolkit does include causal variants, but no CoreML
  conversion of those was found. The REAL-TSE 2026 challenge's headline finding — models trained
  on synthetic mixtures degrade badly on real conversational recordings — applies directly to a
  lecture hall.
- **OpenSpeakerBeam-SS** and similar GitHub projects: research repos; iOS/ONNX acceleration
  described as planned. Not production artefacts.
- **Apple "Voice Isolation" mic mode**: there is no public `AVAudioSession` recording mode that
  performs enrolled-target-speaker extraction. What the platform offers recording apps is voice
  processing (below), which enhances the *device user's* near-end voice for calls. Do not plan
  around a system target-speaker extractor.

Verdict for §C: **not practical on-device for Iconiq today.** Revisit if a causal CoreML TSE with
a clear licence ships; budget-wise it would also roughly double the audio-model footprint
(~56 MB more) and add a second always-on separation pass.

## Mic-side help (AVAudioSession)

From Apple Developer Documentation (fetched):

- **Polar patterns**: `AVAudioSessionDataSourceDescription.supportedPolarPatterns` /
  `setPreferredPolarPattern(_:)` with `.cardioid`, `.subcardioid`, `.omnidirectional`, `.stereo`
  (iOS 7.0+ API; stereo capture sample requires iOS 14+). Direction is relative to the selected
  data source (front/back built-in mic): cardioid on the front source is most sensitive to sound
  in front of the device (WWDC20 session 10226: the system beamforms using multiple physical
  mics to realise the pattern). Availability is per-device — `supportedPolarPatterns` is `nil`
  where unsupported. Practical use: phone on the desk aimed at the lecturer, select the matching
  front/back data source + `.cardioid`, verify via `selectedPolarPattern` after
  `setPreferredPolarPattern`. For stereo you must also set
  `session.setPreferredInputOrientation(...)` and keep it fixed while recording.
- **Voice processing**: `AVAudioIONode.setVoiceProcessingEnabled(_:)` (iOS 13+) enables Apple's
  VoIP processing (echo cancellation, AGC, noise suppression) via AUVoiceProcessingIO;
  `.voiceChat` session mode pairs with it. This targets a near-mouth talker. For far-field
  lecture capture it can pump gain, suppress the lecturer, and distort the reverberant signal
  the diarization/ASR models expect. **Recommendation (unverified by measurement): capture with
  voice processing OFF (e.g. `.default` or `.videoRecording` mode, measurement-style clean
  signal), A/B on recorded lectures before deciding.**
- The diarization/ASR models above all consume **16 kHz mono**. Downmix stereo to mono
  (average channels) — do not feed a channel-selected signal unless A/B tests show a win.
- Biggest practical lever remains placement/external mic: `AVAudioSession.preferredInput` to a
  USB/lavalier directional mic will beat any in-app processing. No figure claimed.

## Risks

1. **Size vs "very lightweight"**: the recommended diarizer is a ~95 MB one-time download
   (plus CAM++ ~16–29 MB). The IPA stays small (models download on first use via
   `loadFromHuggingFace`), but device storage and first-run cost are real. LS-EEND (44.6 MB) or
   offline-only pyannote (~20 MB) are the smaller-footprint fallbacks at accuracy/latency cost.
2. **No verified iPhone speed/thermal/battery numbers** for Nemotron-3 (or CAM++) were found in
   primary sources — all speeds are Mac M-series. ANE-resident split design is encouraging but
   must be measured on target iPhones under thermal load before committing.
3. **Far-field mismatch**: published DERs are mostly headset/near-field or mixed corpora. A phone
   in a lecture hall (far-field, reverberant, audience noise) will be worse; AMI SDM is the
   closest proxy (Nemotron-3: 12.80% @1.04 s NVIDIA card). Budget a recording-based DER check
   with real lectures.
4. **Diarization ≠ clean transcript**: overlapping speech gets labels, but ASR words during
   overlap are often wrong. Focus mode hides them; it does not fix them. Only §C extraction
   would, and it is not shippable today.
5. **Slot identity is arrival-ordered** (Nemotron-3/Sortformer): "Speaker 3" in one session has
   no relation to the next. Cross-session lecturer identity depends entirely on the CAM++
   matching layer (beta model, Iconiq-calibrated thresholds — currently unverified numbers).
6. **Licence corners**: Sortformer FluidAudio HF card (CC-BY-4.0) vs upstream NVIDIA Open Model
   Licence discrepancy; CAM++ upstream FunASR terms; REAL-TSE checkpoint unclear. Nemotron-3
   (OpenMDW-1.1) and pyannote community-1 (CC-BY-4.0) are the cleanest. Get legal eyes on the
   exact artefacts shipped.
7. **Model churn**: FluidAudio CAM++ is explicitly beta; Nemotron-3 CoreML presets are recent
   (model released 2026-09-23; FluidAudio v0.18.6 is 2026-12-08). Pin versions, stage bundles
   locally (`Nemotron3Models.load(config:directory:)` exists) instead of depending on live HF
   downloads in production if possible.
8. **Privacy/biometrics**: voice embeddings are biometric identifiers. Store on-device only,
   file-protected, never in backups/logs; enrolment needs lecturer consent; provide deletion.
   Audio itself never leaves the device for diarization (notes LLM is a separate Iconiq concern).

## Open items to verify before building

- RTFx / duty cycle / thermals of `fast32-split-w8a8` + streaming ASR concurrently on the
  oldest supported iPhone (ANE contention between diarizer and ASR is the real battery question).
- CAM++ cosine threshold calibration on Iconiq lecture recordings (replace the 0.55 proposal).
- Whether `.cardioid` improves DER/WER vs `.omnidirectional` for a desk phone position.
- Voice processing on/off A/B (recommendation above is reasoning, not measurement).
- Legal sign-off: Nemotron-3 OpenMDW-1.1 obligations for a paid app; CAM++ upstream terms.

## Sources

- FluidAudio repo, `Package.swift` (iOS 17, Apache-2.0): https://github.com/FluidInference/FluidAudio
- FluidAudio diarization docs — GettingStarted (Sortformer/LS-EEND/pyannote comparison, enrolment notes): https://github.com/FluidInference/FluidAudio/blob/main/Documentation/Diarization/GettingStarted.md
- FluidAudio Sortformer docs (streaming params, 0.5/0.25/0.1 post-processing defaults, enrolment): https://github.com/FluidInference/FluidAudio/blob/main/Documentation/Diarization/Sortformer.md
- FluidAudio Nemotron-3 docs (presets, split-w8a8 "iOS pick", word-attribution pattern): https://github.com/FluidInference/FluidAudio/blob/main/Documentation/Diarization/Nemotron3.md
- FluidAudio `Nemotron3Types.swift` / `Nemotron3Diarizer.swift` / `Nemotron3Models.swift` (preset values, `segments` 0.5 threshold, no enrol API): https://github.com/FluidInference/FluidAudio/blob/main/Sources/FluidAudio/Diarizer/Nemotron3/
- FluidAudio `CampPlusEmbedder.swift` (192-d, `embed`, `cosine`, beta note): https://github.com/FluidInference/FluidAudio/blob/main/Sources/FluidAudio/Speaker/CampPlusEmbedder.swift
- FluidAudio benchmarks (CAM++ EER/cosines; pyannote offline AMI/VoxConverse; Sortformer M2 AMI; LS-EEND M4 Max AMI): https://github.com/FluidInference/FluidAudio/blob/main/Documentation/Benchmarks.md
- FluidAudio Nemotron-3 CoreML benchmarks (M5 Pro preset DERs/RTFx/sizes): https://huggingface.co/FluidInference/nemotron-3-diarization-coreml/blob/main/BENCHMARKS.md
- FluidAudio HF model repos (file-tree sizes, licences): https://huggingface.co/FluidInference/diar-streaming-sortformer-coreml · https://huggingface.co/FluidInference/ls-eend-coreml · https://huggingface.co/FluidInference/speaker-diarization-coreml · https://huggingface.co/FluidInference/campplus-coreml
- NVIDIA Nemotron-3-Diarization card (DER tables, 8 speakers, streaming configs, OpenMDW-1.1, 2026-09-23): https://huggingface.co/nvidia/Nemotron-3-Diarization
- NVIDIA streaming Sortformer v2.1 card (DER tables, latencies, 117 M params): https://huggingface.co/nvidia/diar_streaming_sortformer_4spk-v2.1
- Streaming Sortformer paper: https://arxiv.org/abs/2507.18446 · Sortformer paper: https://arxiv.org/abs/2409.06656
- pyannote community-1 card (benchmarks table, CC-BY-4.0, exclusive diarization): https://huggingface.co/pyannote/speaker-diarization-community-1
- Argmax OSS Swift (SpeakerKit API, iOS 16, MIT): https://github.com/argmaxinc/argmax-oss-swift
- Argmax SpeakerKit announcement (size/speed claims): https://www.argmaxinc.com/blog/speakerkit
- Argmax SDBench paper (Falcon highest DER on CALLHOME/AMI-IHM; SpeakerKit 9.6× vs pyannote): https://arxiv.org/abs/2507.16136
- Argmax OpenBench (community-1 / Sortformer / Nemotron-3 DER + speed factors, M2 Ultra): https://github.com/argmaxinc/OpenBench/blob/main/BENCHMARKS.md
- sherpa-onnx (offline diarization Swift example, model releases, Apache-2.0): https://github.com/k2-fsa/sherpa-onnx · https://k2-fsa.github.io/sherpa/onnx/speaker-diarization/swift.html
- Picovoice Falcon (batch, unlimited speakers, vendor DER claim): https://picovoice.ai/products/voice/speaker-diarization/ · iOS docs: https://picovoice.ai/docs/quick-start/falcon-ios/
- Picovoice Bluebird (streaming <250 ms claim, BETA): https://picovoice.ai/products/voice/streaming-speaker-diarization/
- Picovoice Eagle (enrol in seconds, frame scores, iOS 16+): https://picovoice.ai/docs/quick-start/eagle-ios/ · https://picovoice.ai/products/voice/speaker-recognition/
- VoiceFilter-Lite paper (2.2 MB, WER gains): https://arxiv.org/abs/2009.04323 · https://www.isca-archive.org/interspeech_2020/wang20z_interspeech.html
- REAL-TSE BSRNN CoreML conversion (sizes, M3 Max RTF, licence note): https://huggingface.co/ferdinandl007/REAL-TSE-BSRNN-CoreML
- REAL-TSE Challenge 2026 (synthetic→real degradation, causal/non-causal baselines): https://arxiv.org/abs/2607.15198 · https://real-tse.github.io/challenge
- Apple — `AVAudioSession.PolarPattern`: https://developer.apple.com/documentation/avfaudio/avaudiosession/polarpattern
- Apple — `setPreferredPolarPattern(_:)` / `supportedPolarPatterns`: https://developer.apple.com/documentation/avfaudio/avaudiosessiondatasourcedescription/setpreferredpolarpattern(_:)
- Apple — Capturing stereo audio from built-in microphones: https://developer.apple.com/documentation/avfaudio/capturing-stereo-audio-from-built-in-microphones
- Apple — WWDC20 "Record stereo audio with AVAudioSession" (cardioid beamforming explanation): https://developer.apple.com/videos/play/wwdc2020/10226
- Apple — `setVoiceProcessingEnabled(_:)` (AUVoiceProcessingIO): https://developer.apple.com/documentation/avfaudio/avaudioionode/setvoiceprocessingenabled(_:)
- Apple — Using voice processing (sample, iOS 17+): https://developer.apple.com/documentation/avfaudio/using-voice-processing
