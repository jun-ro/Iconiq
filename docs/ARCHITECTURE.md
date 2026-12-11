# Iconiq architecture

Iconiq is a native iOS app for lectures. It transcribes speech on the phone, can follow one chosen
speaker, writes notes while the lecture runs, and then makes teaching images and narrated videos.

Research behind each decision is in `docs/research/`. Where this file and a research file disagree,
this file wins.

## Goals, in order

1. Never lose a recording or a transcript.
2. Stay light: small app, bounded memory, low battery use, no server of our own.
3. Accurate notes and teaching media. Every claim points back to the transcript.
4. A quiet, near-black, tactile interface with one living object (the circle).

## Decisions

| Topic | Decision |
|---|---|
| Minimum iOS | 17.0. Newer APIs sit behind `if #available` |
| Speech, default everywhere | FluidAudio Nemotron Streaming EN 0.6B, 560 ms tier, about 600 MB on demand. The user rejected Apple speech as slow and inaccurate |
| Speech, backup if Nemotron cannot run | Parakeet Unified EN streaming, **fp16** encoder, about 1.2 GB. Confirmed to load on A16 (FluidAudio issue 828). Known to drop words after pauses (issue 1194), so backup only |
| Apple `SpeechAnalyzer` | Manual choice in Settings only. Never default, never switched to without asking |
| Speaker focus | FluidAudio Nemotron-3 diarizer, preset `fast32-split-w8a8`, about 95 MB on demand, optional |
| Known voices | CAM++ embedding, stored as a vector only. The app suggests a match, the user confirms |
| Voice separation | Not in v1. Overlapping speech is marked, never guessed |
| Notes | Any OpenAI-compatible `/chat/completions` endpoint with the user's own key |
| Teaching media | The LLM returns a strict JSON scene plan. The app draws it and writes an MP4. No model-written code runs |
| Narration | `AVSpeechSynthesizer.write` |
| Equations | KaTeX, bundled, rendered by our own fixed template in an offline `WKWebView` |
| Storage | Plain files, one folder per session. No database |
| Build | XcodeGen + local Swift package, GitHub `macos-26` runner, unsigned IPA |
| Extensions | None in v1, because each one costs a sideloading App ID |

## Modules

Everything except the thin app target lives in `Packages/IconiqKit`.

| Module | Depends on | Owns |
|---|---|---|
| `IconiqCore` | Foundation only | Models, protocols, patch and attribution logic, scene validation, file store |
| `IconiqSpeech` | Core, FluidAudio | Microphone, audio session, speech engines, diarization, voice matching, model downloads |
| `IconiqCleanup` | Core | On-device filler and stutter tagger adapted from Hex. Hides words, never writes new ones |
| `IconiqSync` | Core | Folder sync: WebDAV over Tailscale, Google Drive |
| `IconiqCloud` | Core | LLM client, provider presets, Keychain, live notes engine |
| `IconiqMedia` | Core | Scene planning, drawing, narration, MP4 and image export, resumable jobs |
| `IconiqUI` | Core | Design tokens, circle, ASCII visualizer, all screens, demo data for previews and screenshots |
| `Iconiq` (app) | all | Composition root |

Rules:

- Feature modules never import each other. They meet through the protocols in `IconiqCore`.
- `IconiqCore/Contracts` is frozen. Ask the architect before changing it.
- The package uses tools version 6.2 and Swift 5 language mode. New public types are `Sendable`.
- FluidAudio is pinned exactly to 0.18.6 with `traits: ["Diarizer"]`, which drops text-to-speech and
  the text-normalization binary.
- No other third-party Swift package.
- Secrets go through `SecretStoring` in Core. Downloadable models are `ModelInstalling` values that
  `ModelManager` in Core combines, so Speech and Cleanup never meet.
- The session coordinator lives in `IconiqCore/Coordinator` and uses protocols only, so it can be tested with
  fakes. The app target only connects real implementations.

## Audio and speech

```
AVAudioEngine tap -> 16 kHz mono Float32 AudioChunk (absolute startSample)
   -> SpeechEngine    -> SpeechEvent.partial / .words
   -> SpeakerTracker  -> SpeakerFrames (10 ms per frame)
   -> level meter     -> circle and visualizer
SpeakerAttributor (Core) joins words and frames by absolute time, never by arrival order.
```

- Audio is kept after a session only if the user turns that on. See Reference device for the temporary safety file.
- Queues between stages are bounded. If the diarizer falls behind, drop diarization, never speech.
- Settled words are appended to disk at least every 5 seconds.
- **Nemotron rollover.** FluidAudio re-decodes its whole token list on every partial, so cost grows with
  session length. At a pause after 3 minutes, or at 5 minutes at the latest, call
  `finishWithTokenTimings()`, emit the words, then `reset()` and add the elapsed time as an offset.
  `getTokenTimings()` gives live word times in between.
- **Compute units.** Pass `.cpuAndNeuralEngine` everywhere. `Nemotron3Models.loadFromHuggingFace`
  defaults to `.all`, which can pick the GPU, and GPU work is not safe in the background.
- Pause on interruptions, resume when iOS says so, and handle route changes.
- When thermal state is serious, pause diarization first. Speech goes last.

### Speaker attribution

- Average each slot's probability over the word's frames. Highest slot at or above 0.5 wins.
- Two or more slots at or above 0.5: `overlap`. None: `unknown`. Frames not there yet: `pending`.
- Focus is a view and notes filter. The stored transcript is always complete.
- Voice match suggestion: cosine at or above 0.55, and 0.08 above the next voice. These are unproven
  starting values, so they live in one config struct.

## Notes

- Live pass when there are at least 40 new settled words and 120 s since the last pass.
  One request in flight. Send the compact note state plus new transcript only.
- The model returns a `NotePatch`. Invalid patches change nothing and do not advance the watermark.
- A final pass at Finish reads the whole transcript.
- With a focused speaker, only that speaker's words are sent.
- Backoff is 60 s times failures, capped at 5 minutes. Honour `Retry-After`. Stop on 401.
- The API key lives in the Keychain, and is never logged or written to a file.
- Provider presets, in this order: OpenCode Go (default), OpenCode Zen (paid models), OpenRouter, custom.
- OpenCode Go: base URL `https://opencode.ai/inference/go/openai/v1`, model list at
  `https://opencode.ai/inference/go/v1/models`. Default model `deepseek-v4.1-flash`, backup `glm-5.3-flash`.
  Hide or clearly mark models that train on user data.
- Go requests identify honestly as `Iconiq/<version>` and send a stable `x-opencode-session` per lecture. Go
  expects coding-agent traffic and may refuse lecture notes. The app says so in Settings, shows a refusal
  plainly and offers another provider. Iconiq never poses as another client.
- Before the first request the app says which provider will receive transcript text.

## Teaching media

1. Plan: notes and transcript segments go in, `ScenePlan` JSON comes out.
2. Validate in Core: ids, source references, numbers against the source, text limits, allowed graph
   functions. Send errors back to the model, at most 2 repairs. Drop scenes that still fail.
3. Narrate per sentence, measure real durations, place reveals.
4. Proof frames go through Vision OCR and are compared with the plan.
5. Draw with Core Graphics as a pure function of scene and time. Write H.264 and AAC.
6. Save after every scene. A stopped job resumes from its manifest.
7. Export each scene's last frame as an image.

The job starts by itself after Finish. On iOS 26+ it uses `BGContinuedProcessingTask`, otherwise it
runs in the foreground and resumes when the app opens again.

## Storage

```
Application Support/Sessions/<uuid>/
  session.json       SessionMeta, atomic write
  transcript.jsonl   one TranscriptSegment per line, append only, last line per id wins
  notes.json         LectureNotes
  plan.json          ScenePlan
  media/             manifest.json, sentence audio, stills, video.mp4
```

Files use `completeUntilFirstUserAuthentication` protection so recording works while the phone is locked.

## Folder sync

The user wants automatic sync to a folder on their own computer over Tailscale, or to Google Drive.
Version 1 copies from phone to destination only. Deleting on the phone never deletes the copy.

- One `SyncDestination` protocol, two implementations, both on plain `URLSession`.
- Tailscale: WebDAV over HTTPS. The computer runs `rclone serve webdav` on localhost with a password, behind
  `tailscale serve`. Never use Funnel, which would make it public. Build this one first.
- Google Drive: OAuth with PKCE in `ASWebAuthenticationSession`, `drive.file` scope only. Test sign-in on a
  re-signed build before finishing the rest, because the bundle ID may change.
- Sync when a session finishes and again when the app opens. Do not promise sync while the phone is locked
  until it is tested on a real iPhone. Details are in `docs/research/07-folder-sync.md`.

## Speech cleanup

Adapt Hex's on-device cleanup tagger (29 MB, MIT code), with credit. The original transcript is always kept;
cleanup only changes what is shown. Test on lecture text before making it the default.

## Interface

`docs/design/mockup.html` is the layout to build, based on the user's sketch. It replaces the lens and the
screen layouts in the research: a glowing circle on top, lyric-style live text, one round main button, and an
ASCII visualizer at the bottom that appears only during a live session. The visualizer follows real
microphone level, dips under the main button, turns orange for the followed voice and grey for others, and
stops moving with Reduce Motion or when the app is not visible.

Visual rules from the user:

- No thin outlines anywhere. Surfaces separate by solid fill, light and depth. Sheets end in crumbling ASCII.
- No thin text. Body is semibold or heavier, live text is extra bold. Icons use thick rounded strokes.
- The main controls are one liquid. Start splits into three drops. Pausing cools them to still grey. Holding
  Finish pulls the drops back together, and letting go early cancels. Build it with `Canvas`, blur and
  `alphaThreshold`. VoiceOver gets a normal Finish action with no hold.
- Controls have icons only, with VoiceOver labels. The visualizer leaves a clear gap around them. A quick tap
  on Finish dips the drop toward the center to hint at the hold.
- Matte, not glossy: near-flat color, no highlights, restrained glow.
- The mockup wins over research tokens where they differ.

Other color and motion tokens are in `docs/research/06-hex-and-design.md`, section 3.1. It takes qualities from
Hex, not its name, logo or character. Support Dynamic Type, VoiceOver and Reduce Motion from the start.

Launch arguments for screenshots: `--demo <home|empty|live|speakers|notes|media|settings>`.

## Reference device

iPhone 14 Pro (A16, 6 GB memory, Dynamic Island) on iOS 26.

- Nobody has shown that the Nemotron int8 encoder runs on A16. Use the `encoder_int8_v2` file that FluidAudio
  0.18.6 downloads. Try `.cpuAndNeuralEngine` first with a time limit, then `.cpuOnly`. FluidAudio's own notes
  say CPU is the better iOS choice for this encoder (fast load, about 140 MB). Remember what worked per model
  and OS version.
- After installing a model, load it once and run a short test before reporting it as installed.
- If the engine fails during a lecture, never switch to Apple speech and never stop recording. Keep writing
  audio, show that text will follow, and transcribe the saved audio afterwards.
- For that reason every session writes a small temporary safety audio file. It is deleted once the transcript
  is complete, unless the user keeps audio.
- With no model installed, the first screen asks for the download. Start stays available and records audio to
  transcribe later.

## Not proven yet

These need a real iPhone: speed, heat, battery and memory over 3 hours, recording with the screen locked,
speaker accuracy in a lecture hall, and render speed at 1080p.
