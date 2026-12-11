# 03 — Inference (OpenCode Zen / Go) and live notes design

Research date: 2026-12-10. Primary sources opened for this report are listed under
[Sources](#sources). Anything not verified against a primary source is marked
**unverified**. No API key belonging to the user was used, printed or looked for;
the only live calls made were unauthenticated requests to public models/usage
endpoints and unauthenticated inference requests expected to be rejected.

> Naming note: the Oct/Nov 2026 OpenCode documentation at opencode.ai calls the
> pay-as-you-go gateway's models “Console models”. The project brief calls it
> “OpenCode Zen”. This report uses the brief's names (Zen = pay-as-you-go Console,
> Go = subscription) and quotes the documentation's wording verbatim in
> [Privacy and terms](#privacy-and-terms-read-this-before-choosing-free-models).

---

## Recommendation (read this first)

1. **Build one small OpenAI-compatible client** (`POST {baseURL}/chat/completions`,
   `Authorization: Bearer <key>`, non-streaming for live patches) and make the
   provider a setting: base URL + model ID + optional API family. Every provider
   worth using — Zen paid, OpenRouter, Groq, Cerebras, a self-hosted Ollama/
   llama.cpp/vLLM server — is reachable by changing those three values. Do **not**
   build separate Anthropic/Google clients for v1; use each model's
   `recommended_api` from the models endpoint (see table below) only if you ever
   add a native-API provider.
2. **For OpenCode specifically, design around Zen pay-as-you-go paid models, not
   Go and not Zen free models.** Zen's docs say paid models (or Go) may be used
   “from other clients”, but free-tier chat models “require OpenCode”. Go's docs
   restrict it to OpenCode and “other coding agents that produce similar types of
   requests” and require coding-agent traffic, a self-identifying user agent and
   an `x-opencode-session` header. Lecture-note traffic is not coding-agent
   traffic, so Go is contractually risky for Iconiq even though the endpoint
   technically accepts any client that sends those headers (verified live, below).
3. **Never send private lecture text to a free model by default.** Most Zen free
   models explicitly “may be used to improve the model” / are “retained and used
   to improve the model” during the free period. The two zero-retention free
   exceptions on Zen are DeepSeek V4.1 Flash Free and Hy4 Flash Free — and even
   those are free-tier models that require the OpenCode client per Zen's docs.
   Default to a cheap paid zero-retention model (e.g. DeepSeek V4.1 Flash,
   GLM-5.3 Flash on Zen — prices below) and show the user, per model, the
   retention/training line from the table in [Privacy and terms](#privacy-and-terms-read-this-before-choosing-free-models).
4. **Live notes: incremental patches every ~3 minutes of *settled* transcript,
   not a rewrite, and not per-utterance.** Send only the new transcript delta
   plus a compact note state; have the model return a small list of patch
   operations (append section / append bullet / replace bullet). Keep a
   “covered up to segment N” watermark that only advances on success. This is
   the Hex pattern (live chapters every 180 s over ≤3,600 chars, final summary
   once at Stop) generalised from chapters to note sections. Granola-style
   “enhance once at the end” alone is cheaper but gives no live notes; combine
   both: live patches during, one reconciling final pass at Stop.
5. **Offline:** transcript and note state live on-device first; unsent deltas go
   into a persisted outbox. Failed calls back off (Hex: +60 s per consecutive
   failure, capped at 5 min of meeting time) and never lose transcript. On
   reconnect, send the accumulated delta (truncated to the newest ~1,200 tokens
   if the backlog is huge, marking the gap).
6. **Apple Foundation Models: useful offline fallback for tiny jobs only**
   (provisional title, “still same topic?” chapter check like Hex), not the main
   note writer — 4,096-token session context, iOS 26+, Apple-Intelligence-capable
   devices only, availability can be `.unavailable` for three different reasons.
   A 60-minute lecture is ~12k tokens by the estimate below; it does not fit.

**Main risk:** terms, not technology. Go keys used from a non-coding app, and
free Zen models used from any client other than OpenCode, sit outside the
published terms and can be blocked or rate-limited at any time (live-verified
error responses below). The free-model data terms are the second risk: several
free models train on / retain your lecture text during the free period.

---

## Part 1 — API reference

### Base URLs and endpoint paths (verified)

From the Zen and Go docs' endpoint tables and from the unauthenticated models
endpoints (which return per-model `api.<family>.base_url` and `recommended_api`):

| Family | Zen base URL | Go base URL | Path appended by client |
|---|---|---|---|
| OpenAI Chat Completions | `https://opencode.ai/inference/openai/v1` | `https://opencode.ai/inference/go/openai/v1` | `/chat/completions` |
| OpenAI Responses | `https://opencode.ai/inference/openai/v1` | `https://opencode.ai/inference/go/openai/v1` | `/responses` |
| Anthropic Messages | `https://opencode.ai/inference/anthropic/v1` | `https://opencode.ai/inference/go/anthropic/v1` | `/messages` |
| Google generateContent | `https://opencode.ai/inference/google/v1beta` | `https://opencode.ai/inference/go/google/v1beta` | `/models/{model}:generateContent` |
| Google Interactions | `https://opencode.ai/inference/google/v1beta` | `https://opencode.ai/inference/go/google/v1beta` | **unverified** (models endpoint lists this API; path not in docs opened) |
| System One / decision | `https://opencode.ai/inference/systemone/v1` | `https://opencode.ai/inference/go/systemone/v1` | `/systemone` |
| Embeddings (OpenAI format) | `https://opencode.ai/inference/openai/v1` | `https://opencode.ai/inference/go/openai/v1` | `/embeddings` |
| Images | `https://opencode.ai/inference/openai/v1`, `.../xai/v1`, `.../google/v1beta` | — | `/images/generations` (OpenAI/xAI native) |
| Video (Grok Imagine) | `https://opencode.ai/inference/xai/v1` | — | `POST /videos/generations`, poll `GET /videos/{request_id}` |

Key Zen sentence: “Each model is listed with its native API, but every text model
also works through the other APIs, which Console translates.” (Zen docs,
Endpoints). Practical consequence for Iconiq: pick **one** family (Chat
Completions) and it will work for every text model on both Zen and Go, through
translation — but check the models endpoint per model, because not every model
lists every family, and some list only e.g. `responses` or `messages` as
`recommended_api`.

### Auth, headers, models list, usage

- Auth header (docs examples for Zen System One/embeddings and Go
  decision/embeddings/usage): `Authorization: Bearer $OPENCODE_API_KEY`,
  `Content-Type: application/json`. The user brings their own key; store it in
  the iOS Keychain, never in the app binary or a backend you control.
- Go additionally **requires** (docs, “Where can I use it?”):
  1. “Send typical coding agent traffic”
  2. “Identify itself with its own user agent, such as `my-coding-agent/1.0`,
     rather than a generic SDK or HTTP-library name.”
  3. “Send a stable session ID in `x-opencode-session` for each conversation so
     we can optimize routing and prompt caching.”
  Exception: “Decision and embedding requests don't need `x-opencode-session`, so
  any client, such as a RAG library, a memory provider or a script, can call them
  with your Go key.”
- Models list (public, no key — verified live 2026-12-10):
  - Zen: `GET https://opencode.ai/inference/v1/models` → HTTP 200, 117 models at
    check time. Each entry has `id`, `cost.text.input.price` / `output.price`
    (per 1M tokens), `limit.context` / `limit.output`, `modalities.input`,
    `capabilities` (`tools.supported`, `structured_output`, `temperature`, …),
    `api` (per-family `base_url`), `recommended_api`.
  - Go: `GET https://opencode.ai/inference/go/v1/models` → HTTP 200, 37 models
    at check time, same shape plus `go.monthly_usage`, `go.training`, `go.zdr`.
  - This is the right way for Iconiq to populate its model picker and to gate
    features (only offer JSON-schema output for models with
    `capabilities.structured_output == true`; only offer image input for models
    whose `modalities.input` lists images). **Unverified:** whether the models
    endpoint stays public/unauthenticated long-term, so cache it and ship a
    built-in fallback list.
- Go usage: `GET https://opencode.ai/inference/go/v1/usage` with the Go key →
  `{usage:{rolling:{status,percent,resetsAt}, weekly:{…}, monthly:{…}}}`.
  “Requests without a valid key return HTTP `401`. Keys Go doesn't cover return
  HTTP `403`” with an `EntitlementError` body (Go docs, Usage).
- Go responses report allowance consumption in `opencode.allowance` (Go docs,
  Usage limits) — **unverified** field-by-field shape; the linked inference API
  page (`/console/api/inference`) is a JavaScript app that did not render to the
  scraper on 2026-12-10, so treat any `opencode.allowance` parsing as defensive.

### Streaming, tools, JSON schema, image input

- **Streaming:** Chat Completions / Responses / Messages on Zen and Go are the
  providers' native formats proxied/translated, so server-sent-event streaming
  is expected — **unverified** for Zen/Go specifically (no authenticated test
  was made, and the inference API reference page did not render). Iconiq's live
  patches are small (~150 output tokens, below); use **non-streaming** there and
  avoid the question entirely. Stream only the final post-session rewrite if
  desired, and even then it is optional.
- **Tool calling:** per-model `capabilities.tools.supported` in the models
  endpoint (true for most chat models listed; false for decision models).
  Iconiq does not need tools for notes — a structured JSON patch (below) is
  simpler, works through translation layers, and avoids tool-choice dialect
  differences between Chat Completions, Responses and Messages. **Unverified:**
  tool-call dialect fidelity through Zen/Go translation.
- **JSON schema / structured output:** `capabilities.structured_output` is
  present (true) for many models in both lists (e.g. Zen `big-pickle`,
  `deepseek-v4.1-flash-free`, `gpt-5-nano`; Go `deepseek-v4.1-flash`,
  `glm-5.3`, `grok-4.7`) and absent/false for others (e.g. some Zen Qwen Plus
  entries in the cheap list had no `structured_output` flag). Design: request
  structured output **only** when the flag is true; otherwise prompt for a JSON
  object and decode tolerantly (strip fences, require ids to match). Never
  assume a model supports it because another model on the same endpoint does.
- **Image input:** per-model `modalities.input` lists what is accepted (e.g.
  Go `deepseek-v4.1-flash`: text + jpeg/png/gif/webp; Zen `gpt-5-nano`: text +
  images). For Chat-Completions-style calls, images are content parts
  (`image_url` / data URL) in the OpenAI format; Zen docs note for
  `qwen3.8-omni-flash` “Send audio and video as a `data:` URL or a public HTTPS
  URL, since raw base64 is rejected” (**unverified** whether that restriction
  applies to images/models generally). Iconiq v1 notes are text-only; image
  input matters only for the later teaching-image agent, which should use the
  image models (`gpt-image-2.5-sunburst`, `gemini-nano-banana-2.1`,
  `grok-imagine-image-2.0` on Zen) on their native endpoints above.

### Rate limits and prices

**Go** (subscription, verified from Go docs): plans Go $10/mo, Go Plus $40/mo,
Go Teams $20/member/mo. One shared allowance across paid models: “The 5-hour
limit is 20% of your monthly allowance”, “The weekly limit is 50% of your
monthly allowance. It resets on Monday at 00:00 UTC”, monthly allowance resets
each billing cycle. Per-model monthly dollar equivalents are in the models
endpoint (`go.monthly_usage`) and on the Go console page, e.g. at check time
DeepSeek V4.1 Flash: $100 (Go) / $200 (Go Plus) of list-price usage per month;
Beam/Iceman/SubQ contributor free models: ∞. Token prices are per 1M tokens,
“the same for Go, Go Plus, and Go Teams”, and decision/embedding models are at
list price with no Go discount.

**Zen** (pay-as-you-go): per-request charging, plus “A processing fee of 4.6% +
$0.31 is added to each credit purchase”. No published per-minute rate limit was
found in the docs opened — **unverified**. Cheap paid chat models relevant to
notes (Zen pricing table, per 1M tokens, input/output/cache-read; read full
table in source):

| Model (Zen ID) | Input | Output | Cache read | Context | Native API |
|---|---|---|---|---|---|
| `gpt-5-nano` | $0.05 | $0.40 | $0.005 | 400k | responses |
| `claude-haiku-5-5` | $0.10 (≤100k ctx) | $0.50 | $0.01 | 1M | messages |
| `gpt-6-luna` | $0.10 (≤272k) | $0.50 | $0.01 | 1.05M | responses |
| `deepseek-v4.1-flash` | $0.12 (60% off; list $0.30) | $0.48 (list $1.20) | $0.0024 | 1M | chat-completions |
| `glm-5.3-flash` | $0.15 | $0.50 | $0.03 | 1M | chat-completions |
| `qwen3.8-flash` | $0.15 | $0.47 | $0.016 | 1M | messages |
| `gemini-3.5-flash-lite` | $0.30 | $2.50 | $0.03 | 1M | interactions |

Go list prices for the same families differ slightly (e.g. Go
`deepseek-v4.1-flash` $0.15/$0.60, `glm-5.3-flash` $0.15/$0.50 — from the Go
models endpoint at check time, including weekday peak multipliers, e.g. ×2
01:00–04:00 and 06:00–10:00 UTC Mon–Fri for DeepSeek on Go). **Always read
prices from the models endpoint at runtime**; the docs tables are snapshots and
several show time-limited discounts (e.g. “Gemini 3.8/3.7/3.6 Flash: The 50%
discount applies through December 31, 2026”; DeepSeek V4.1 Flash Ultra Fast
“is temporary and only available for a limited time”).

### Example requests and (verified) responses

Chat Completions via Zen (paid model, user's own key):

```bash
curl https://opencode.ai/inference/openai/v1/chat/completions \
  -H "Authorization: Bearer $OPENCODE_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "deepseek-v4.1-flash",
    "messages": [
      {"role": "system", "content": "You return only a JSON patch object."},
      {"role": "user", "content": "…new transcript delta + compact note state…"}
    ],
    "temperature": 0.2,
    "max_tokens": 400
  }'
```

Expected response shape is the OpenAI Chat Completions shape through
translation — **unverified** verbatim for an authenticated Zen call (see
Streaming above); code against `choices[0].message.content` defensively.

Unauthenticated probes actually made on 2026-12-10 (no key sent):

| Request | Result |
|---|---|
| `POST /inference/openai/v1/chat/completions` (Zen), `model=deepseek-v4.1-flash-free`, no key | HTTP 429 `{"type":"error","error":{"type":"FreeUsageLimitError","message":"Free usage limit reached. Free models work in OpenCode (https://opencode.ai); subscribe to OpenCode Go to keep going: …"}}` with `Retry-After: 81298` |
| `POST /inference/openai/v1/chat/completions` (Zen), paid `deepseek-v4.1-flash`, no key | HTTP 401 `{"type":"error","error":{"type":"AuthError","message":"Missing API key."}}` |
| `POST /inference/go/openai/v1/chat/completions`, no `x-opencode-session` | HTTP 400 `{"type":"error","error":{"type":"MissingSessionID","message":"Request is missing x-opencode-session and cannot be routed efficiently. Please see https://opencode.ai/docs/console/go/#where-can-i-use-it"}}` |
| `POST /inference/go/openai/v1/chat/completions`, with `x-opencode-session` + own UA, still no key | HTTP 401 `{"error":{"type":"authentication_error","message":"OpenCode Go requires an API key"}}` |
| `GET /inference/go/v1/usage`, no key | HTTP 401 `{"type":"error","error":{"type":"AuthError","message":"Unauthorized"}}` |

Takeaways: (a) free Zen chat from a non-OpenCode client is refused/rate-limited
even before auth — exactly as the docs promise; (b) Go chat without a session
header fails fast with 400 before auth; (c) error bodies are small JSON with
`error.type` — branch on HTTP status + `type`, and honour `Retry-After` on 429.

### Privacy and terms (read this before choosing free models)

Verbatim sentences with URLs. “Free models exist now” = Zen docs' Free models
list + pricing table and the unauthenticated models endpoint at check time
(12 free chat/decision IDs returned by the endpoint; the docs pricing table
also lists `tidepool-alpha-free` — present in the docs endpoint table but not
in the endpoint's free-ID filter at check time, **unverified** which list is
canonical today).

**Zen — general:** “All our models are hosted in the US and EU. Our providers
follow a zero-retention policy and do not use your data for model training, with
the following exceptions:” — https://opencode.ai/docs/zen/ (Privacy)

**Zen free models — exceptions (same page, Privacy):**

- “Big Pickle: During its free period, collected data may be used to improve the model.”
- “Muse Ember 1.1 Free: Not used for model training. Data is retained for 30 days.”
- “Tidepool Alpha Free: During its free period, collected data is retained and used to improve the model.”
- “Seaglass Alpha Free: During its free period, collected data is retained and used to improve the model.”
- “Iceman Free: During its free period, collected data is retained and used to improve the model.”
- “Flint 1.1 Free: During its free period, collected data may be used to improve the model. Data is retained for 30 days.”
- “SubQ Savant 1.4 Free: Not used for model training, but requests are retained and may be reviewed by the provider to detect misuse.”
- “Nemotron 3.5 Lightning Free (NVIDIA free endpoints): Trial use only — do not submit personal or confidential data. Your use is logged for security purposes and to improve NVIDIA products and services.”
- “OpenAI APIs: Requests are retained for 30 days…”
- “Anthropic APIs: Requests are retained for 30 days…”
- “Google APIs: Requests are retained for up to 55 days for abuse monitoring…”
- “xAI APIs: Requests are retained for 30 days…”

**Zen free models — zero-retention exceptions (same page, Free models):**

- “DeepSeek V4.1 Flash Free is free on OpenCode for a limited time. Its provider follows a zero-retention policy and does not use your data for model training.”
- “Hy4 flash Free is free on OpenCode for a limited time. Its provider follows a zero-retention policy and does not use your data for model training.”

**Zen free models with no explicit privacy exception stated on that page**
(privacy line **unverified** for these; the general zero-retention sentence
above is the only cover): MiMo-V2.6-Flash Free (“The team is using this time to
collect feedback”), Jev 1.13 Free, Nemotron 3.5 Super VL Free (but see the
NVIDIA trial sentence above, which covers both Nemotron frees).

**Zen paid models:** under the general sentence, paid Zen models are
zero-retention/no-training **except** the listed provider retentions (OpenAI
30d, Anthropic 30d, Google up to 55d, xAI 30d; Mistral “Prompts and other inputs
are not used for training” with retention per Mistral's policy; batches keep
requests/results “for up to about 30 days, even for models whose regular
requests have zero retention”).

**Third-party-app use, Zen:** “Sign in and add credits to use them with
OpenCode, or create an API key for another coding agent.” and “Free-tier chat
models require OpenCode; use paid models or Go from other clients.”
— https://opencode.ai/docs/zen/ . So: paid Zen from Iconiq = within the stated
terms; free Zen chat from Iconiq = not.

**Go — who may use it:** “OpenCode Go is designed for OpenCode and other coding
agents that produce similar types of requests. Traffic is monitored for abuse
that degrades the experience for other users.” — https://opencode.ai/docs/go/
(Where can I use it?). Requirements (1)–(3) quoted in [Auth](#auth-headers-models-list-usage) above.

**Go — FAQ restatement:** “Yes. Go works with OpenCode and other coding agents
that send typical coding-agent traffic, identify themselves with their own user
agent and send a session ID. Claude Code, Codex, Hermes and Pi have been
validated. Apps that don't send a session ID can't use Go models. They can use
pay-as-you-go models, paid from your balance.” — https://opencode.ai/console/go

**Go keys outside the OpenCode CLI:** technically yes for other *coding agents*
that send the session header and coding-agent-like traffic (validated-clients
table on the Go page: Hermes ≥v0.21.6, Claude Code, Codex, ZCode, Pi, jcode,
OpenClaw, Kilo Code CLI, MiMo Code — with “problematic clients” DeepSeek
Harness, GitHub Copilot Chat, Kimi Code tracked separately). For a lecture-notes
app: the docs do not list it, the traffic-shape requirement is not met by
design, and abuse monitoring is explicit. **Do not ship Iconiq features that
require a Go key; optionally accept one best-effort with a clear warning.**
Decision/embedding endpoints are the documented exception for “any client …
with your Go key” (above).

**Go privacy:** “Workspace privacy settings apply to Go. By default, paid
endpoints that train on request data are blocked, and allowed regions are
Europe & United States.” — https://opencode.ai/docs/go/ (Enable restricted
models). Per-model retention table on the same page, e.g. “GLM-5.3-Flash —
0 days”, “Kimi K3 — 0 days”, “Grok 4.7 — 30 days”, “Gemini 4 Argon — 55 days”,
“Claude Haiku 5.5 — 30 days”; and the training-exchange models:
“Muse Spark 1.3 Contributor: Heavily discounted token pricing in exchange for
permission to use your prompts and completions to train future Meta models.”,
“Iceman Contributor Free: Free for a limited time in exchange for permission to
use your prompts and completions to improve the model.”, “Beam Contributor:
Free in exchange for permission to use your prompts and completions to train
models. Data is retained for 30 days…”, “Muse Ember 1.1 Free: Free for a
limited time. No data training… Data is retained for 30 days.”,
“SubQ Savant 1.4 Free: …No data training… but requests are retained and may be
reviewed by the provider to detect misuse.” Also: “DeepSeek: ZDR agreement is
renewed monthly. The current agreement is valid through December 31, 2026.”
— all https://opencode.ai/docs/go/ (Privacy).

**Go free models at check time** (Go docs usage-limits section + Go models
endpoint, 4 free IDs): Beam Contributor (“Free. Not available in Angola,
Belarus, Cambodia, China… Russia, Syria…” — full list on page), SubQ Savant
1.4 Free (“Free for a limited time”), Muse Ember 1.1 Free (“Free for a limited
time. Availability is limited to regions permitted by Meta's Geographic Use
Policy”), Iceman Contributor Free. Their training/retention terms are the
sentences quoted just above — Beam and Iceman both train/improve on your data.

**Bottom line for private lecture text:** safe-by-default choices are paid
zero-retention models (Zen paid DeepSeek/GLM/Qwen/MiniMax family per the
general sentence, or Go 0-day models *if* you accept the coding-agent terms
problem). Anything with “Free” in the name needs a per-model terms check in
the app UI before use. Note the abuse-monitoring retentions (30–55 days) on
OpenAI/Anthropic/Google/xAI-backed models even when paid.

---

## Part 2 — Alternatives with the same client

All of these speak OpenAI Chat Completions at `POST {base}/chat/completions`
with `Authorization: Bearer <key>`; switching is base URL + key + model ID.
Base URLs below are from each provider's own docs (search results opened
2026-12-10). Model IDs/prices change; treat them as examples, not constants,
except where a docs page is quoted.

| Provider | Base URL | Notes for Iconiq |
|---|---|---|
| OpenRouter | `https://openrouter.ai/api/v1` | “Use OpenRouter as a drop-in replacement for OpenAI SDKs” — model IDs are `author/model` slugs (e.g. `openai/gpt-4o-mini` in their docs). Good BYOK default alternative; per-model data policies vary by upstream provider — **unverified** per model. |
| Groq | `https://api.groq.com/openai/v1` | Note the `/openai/v1` path (not bare `/v1`). Fast Llama-family serving; retention terms **unverified** in this pass. |
| Cerebras | `https://api.cerebras.ai/v1` | “Use OpenAI client libraries with Cerebras Inference” by changing key+base URL+model. Example model in their docs: `qwen-3.8-27b` (**unverified** current availability). |
| OpenAI direct | `https://api.openai.com/v1` | Native; 30-day abuse-monitoring retention per Zen's summary of OpenAI policy. |
| Ollama (self-hosted / LAN) | `http://localhost:11434/v1` (docs example) | “The local API at `http://localhost:11434` does not require authentication” — on iOS `localhost` is the phone, so point at a Mac/LAN server (`http://<mac-ip>:11434/v1`) **unverified** under iOS App Transport Security / local-network permission; key field can be the literal `ollama` per their OpenAI-compat docs. llama.cpp server and vLLM expose the same shape — base URLs **unverified** in this pass. |
| LM Studio / Unsloth / llama.cpp presets | provider-specific | anarlog (below) lists “an OpenAI-compatible local server such as Ollama, LM Studio, or Unsloth” as supported — same client pattern. |

**Apple Foundation Models (on-device, no network).** Verified facts:

- Framework: `FoundationModels`, `SystemLanguageModel.default`, `LanguageModelSession`.
  Availability is iOS 26.0+ / iPadOS 26.0+ / macOS 26.0+ / visionOS 26.0+
  (Apple docs pages for `SystemLanguageModel.Availability`).
- “Apple's on-device foundation model has a context window of 4096 tokens per
  language model session.” — Apple TN3193, *Managing the on-device foundation
  model's context window* (developer.apple.com/documentation/technotes/tn3193).
  Everything counts: instructions, prompts, tool definitions/schemas, Generable
  schemas and responses. Exceeding it throws and the session stops; create a new
  session seeded with a summary/first+last transcript entries.
- Availability must be checked: `.available`, or `.unavailable(.deviceNotEligible)`
  (“The device does not support Apple Intelligence”), `.appleIntelligenceNotEnabled`,
  `.modelNotReady` (“Models are downloaded automatically based on factors like
  network status, battery level, and system load”). — Apple docs,
  `SystemLanguageModel.Availability.UnavailableReason`.
- “For a list of supported devices, see Apple Intelligence.” — Apple
  `SystemLanguageModel` docs (the exact device list itself is **unverified**
  from a primary Apple page in this pass; secondary sources say iPhone 15 Pro
  and later / A17 Pro+ — do not hard-code a device list, use `availability`).
- Structured output exists via `Generable` types; Hex uses the on-device model
  for live chapters for exactly this reason (below).
- Private Cloud Compute variant exists (`PrivateCloudComputeLanguageModel`,
  32K context per secondary sources — **unverified** from Apple primary in this
  pass); it is a network call to Apple, not on-device, so do not count it as
  offline.

Fit for Iconiq: offline provisional title + chapter-boundary classification on
small deltas (≤3,600 chars ≈ 1,200 tokens, Hex's budget) fits comfortably;
full-lecture note writing does not (needs chunking + combine passes, more code,
worse quality). Use it as the no-network/no-key fallback, gated on
`availability == .available` and `supportsLocale()`.

---

## Part 3 — How live notes should work

### What existing open-source tools actually do

**Hex** (github.com/anomalyco/hex) — the closest studied implementation.
From `src/meeting/chapters.rs` and `src/meeting/notes.rs` (primary source,
opened raw on GitHub):

- *Live chapters (Labs), on-device:* every **180 s** of meeting time
  (`PASS_INTERVAL_MS = 180_000`), if ≥40 new words, one pass over the **new
  settled transcript only**, capped at **3,600 chars (~1,200 tokens)** — older
  backlog is skipped with a `[…]` marker. Apple's on-device model (or a
  configured generator) returns {title ≤6 words, one-line summary ≤160 chars,
  `same_topic` bool}. A new chapter opens only when **two consecutive passes**
  depart from the current topic and the current chapter is ≥90 s old
  (`MIN_CHAPTER_MS`); title-word overlap >0.5 also counts as same topic —
  belt and braces against model flakiness. Failures back off **60 s ×
  consecutive failures, capped at 5 min**, timeout 20 s/pass; refusals count
  as “read” (no retry loop). After Stop, one boundary-refinement call per
  chapter boundary (30 s deadline) moves the boundary to the line where the
  topic actually starts; failures keep the live boundary.
- *Notes (final, not live):* provisional title once ≥90 s speech / 600 words,
  refreshed at 10 min, ≤3 attempts (60 s retry). After the meeting ends, **one
  call** over a bounded excerpt (cap 12,000 chars final; title 5,000) writes
  title + ≤2-sentence summary; long meetings are excerpted head/middle/tail
  with `[…]` gaps; context-overflow retries once at half size. Writer is Apple
  Intelligence on-device **or OpenCode when turned on** (`NotesWriter::OpenCode`).
  Hex deliberately does *not* stream full notes during the meeting — chapters
  + provisional title are the live surface, the summary is post-hoc.

**Granola pattern** (and its clones, e.g. cstillick/meeting-notes-app,
alnutile/vibe-code-granola “Amble”, fastrepl/anarlog, michaelwilhelmsen/humla):
transcribe live, type nothing or rough bullets, then **“Enhance” once after
the meeting**: transcript + user's rough notes → one LLM call → structured
notes, user's words kept verbatim (black) with AI additions marked (grey).
anarlog: “Bring your own AI… your own API key, or an OpenAI-compatible local
server such as Ollama, LM Studio, or Unsloth”, summaries via “the latest Claude
Sonnet alias through OpenRouter” by default — i.e. BYOK OpenAI-compatible is
the established clone architecture. Parfait (conrad-vanl/parfait): draft
streams from the *live* transcript at Stop, then is “quietly refined against
the accurate one”, on-device Apple Intelligence with Claude only for over-long
meetings. meeting-copilot (Sane219): local Ollama model with JSON schema merges
4-second-window extractions into action-items/decisions/blockers/questions
buckets, final executive summary at Stop — the per-window extraction pattern,
but with a local model and 3 s windows (token-expensive with a cloud model).

Synthesis: nobody serious rewrites all notes per utterance. The proven shapes
are (a) periodic small passes over deltas (Hex chapters), (b) one enhance pass
at the end (Granola), (c) per-window extraction merged locally (meeting-copilot).

### Recommended design for Iconiq (very lightweight, low token cost)

**Shape:** (a) during the lecture + (b) at Stop, with (c)'s structured merge
done by *your code* applying patches, not by re-sending everything.

- **When to call:** when ≥40 new *settled* words **and** ≥120 s of new speech
  since the last successful pass (Hex uses 180 s/40 words; lectures are
  denser than meetings, so 120 s is a reasonable starting constant — tune on
  device). One call in flight max; if a call overruns, skip to the next tick
  (transcript keeps accumulating; no queue of stale calls). Also call on
  explicit topic pause (≥8 s silence) if ≥600 words buffered. Final pass at
  Stop regardless.
- **What to send:** system prompt (~150 tok, fixed, cacheable) + JSON schema
  instruction (~100 tok) + **compact note state** (section titles + bullet
  texts + ids; ~400–800 tok, grows sub-linearly — cap by abbreviating bullets
  older than the current section to their first line) + **new transcript delta
  only**, `[mm:ss] text` lines, newest ≤3,600 chars (~1,200 tok), with `[…]`
  if older backlog was skipped. Never resend old transcript. Vocabulary line
  (Hex pattern: ≤30 terms × 40 chars) if the user supplies course terms — e.g.
  “Names and terms that may appear: …” — inside the same budget.
- **What comes back:** a `NotePatch` (below) — typically `append_section`
  (new topic) or 1–4 bullet appends/replaces, ~100–200 output tokens. Your
  code applies ops in order, validates section/bullet ids exist, appends to
  the on-device note store, and only then advances the watermark
  (`coveredThroughSegmentID`). Invalid JSON → treat as failure (no advance,
  backoff) or one repair retry with “return valid JSON only”.
- **Offline / failures:** delta queue persisted (SwiftData/Core Data +
  Keychain-held key never persisted in the queue). Backoff like Hex:
  next attempt = now + 60 s × consecutive failures, cap 5 min; 429 honour
  `Retry-After`; 401 → stop calling and surface “check your API key” (do not
  hammer). Refusals/empty → mark delta covered (Hex behaviour) so one bad
  passage cannot wedge the lecture. On reconnect after long offline: send
  newest ≤3,600 chars, mark `[…]` gap; the gaps are acceptable because the
  final pass at Stop re-reads the full transcript anyway.
- **Final pass at Stop:** one call with the **full** transcript (fits: see
  estimate) + current note state → reconciled notes (dedup, fix ASR errors
  against context, order sections). This is the quality pass; live patches
  are allowed to be rougher. If offline at Stop, persist a
  `needsFinalPass` flag and run it on next launch/foreground with network.

### Note data model (Codable, store on-device)

```swift
struct LectureNotes: Codable {          // the compact state you resend
    var title: String                   // provisional, ≤8 words (Hex rule)
    var revision: Int                   // bumped per applied patch
    var sections: [NoteSection]
}
struct NoteSection: Codable {
    var id: String                      // stable, e.g. "s3" — model must reuse, never invent
    var title: String                   // ≤6 words
    var bullets: [NoteBullet]
}
struct NoteBullet: Codable {
    var id: String                      // stable, e.g. "b17"
    var text: String                    // one claim/fact, ≤240 chars target
    var startSeconds: Int?              // first transcript timestamp supporting it
}
struct NotePatch: Codable {             // model output; apply in order
    var baseRevision: Int               // must equal current revision, else drop/retry
    var ops: [PatchOp]
}
enum PatchOp: Codable {
    case appendSection(id: String, title: String)
    case appendBullet(sectionID: String, id: String, text: String, at: Int?)
    case replaceBullet(id: String, text: String)   // ASR correction / refinement
    case setTitle(String)
}
struct TranscriptDelta: Codable {       // what you send (not the model output)
    var fromSegmentID: String; var toSegmentID: String
    var lines: [String]                 // "[12:34] …" settled segments only
    var skippedEarlier: Bool            // → "[…]" marker in prompt
}
```

Rules to encode in the prompt + validator: ids in ops must be either new
(`s<n>`/`b<n>` continuing the numbering you send) or existing ids copied
exactly; bullets ≤2 sentences; no invented names/dates/numbers (Hex's
instructions use exactly this); output language = transcript language;
return **only** the JSON object matching the schema.

### Prompt skeleton (system + user)

```text
SYSTEM (~150 tok):
You maintain lecture notes as small JSON patches. You receive the current
notes (sections/bullets with ids) and NEW transcript lines only. Return one
JSON object: {"baseRevision":N,"ops":[…]} using only appendSection,
appendBullet, replaceBullet, setTitle. Reuse existing section ids; open a new
section only for a genuinely new topic. Each bullet is one fact/definition/
example in ≤2 sentences, in the transcript's language. Use only what the
transcript says — never invent names, dates or numbers. Correct obvious
speech-recognition errors only inside a replaceBullet. Return JSON only.

USER:
Vocabulary: <≤30 course terms, optional>
Current notes (revision N):
<compact JSON: title + sections[ id,title,bullets[id,text] ]>
New transcript since <mm:ss>:
[…]
[12:03] …
```

If the model has `structured_output` (check the models endpoint), send the
`NotePatch` JSON Schema as the response format; otherwise the “JSON only”
instruction + tolerant decode. Temperature 0.2 (configurable; models endpoint
`capabilities.temperature` gates this — some Claude models list it false).

### Token estimate for a 60-minute lecture (arithmetic shown)

Assumptions (**design assumptions, not provider numbers**): continuous speech
at 150 words/min × 60 min = **9,000 words**; English ≈4 chars/token ≈1.33
tokens/word (Apple TN3193: “a token typically represents three to four
characters” in Latin-alphabet languages) → transcript ≈ **12,000 tokens**.
Pass every 3 min → **20 live passes** (first pass may be earlier for the
provisional title, ignore here).

Per live pass (input): system+schema 250 + compact note state ~600 (mid-lecture
average; starts near 0, ends ~1,200) + delta 12,000/20 = 600 ≈ **1,450 tokens**.
Per pass output: patch ≈ **150 tokens**.

| | Input tokens | Output tokens |
|---|---|---|
| 20 live passes | 20 × 1,450 = **29,000** | 20 × 150 = **3,000** |
| Final reconciling pass (full transcript 12,000 + notes ~1,200 + system 250 in; full notes ~1,500 out) | **13,450** | **1,500** |
| **Total per lecture** | **≈42,500** | **≈4,500** |

Contrast — naive “resend everything each pass”: average transcript resent =
6,000 tok × 20 passes = 120,000 input, plus full-note rewrites out
(~800 avg × 20 = 16,000) → ~136k total vs ~47k. The delta+patch design is
≈3× cheaper before caching, and the fixed system/notes prefix is the part
prompt caching (where offered — cache-read prices exist in the models
endpoint, e.g. Zen DeepSeek V4.1 Flash cache-read $0.0024/1M vs $0.12 input)
can discount; **unverified** cache-hit behaviour on Zen/Go translation.

Cost at Zen list prices from the table above (per 1M tokens):
DeepSeek V4.1 Flash $0.12/$0.48 → 0.0425M×$0.12 + 0.0045M×$0.48 ≈
$0.0051 + $0.0022 ≈ **$0.007 per lecture** (+4.6%+$0.31 only on credit
*purchases*, not per request). GPT-5 Nano $0.05/$0.40 → ≈ **$0.004/lecture**.
These exclude any peak multipliers/discount expiry — read live prices from
`GET /inference/v1/models`. On Go, the same usage would draw against the
shared dollar allowance (e.g. DeepSeek V4.1 Flash $100/mo on Go at check
time → ~14,000 such lectures' worth by list price, but the 5-hour 20% window
and weekly 50% caps bind long before that; and see the terms warning — do not
plan around Go).

Apple Foundation Models comparison: 12,000-token transcript ÷ 4,096-token
session (minus instructions/schema/output reserve ~1,000 per Hex's
`RESERVED_TOKENS`) → ≥4 chunk sessions + combine sessions per lecture, all
on-device, no network cost, but iOS 26 + eligible device + availability
checks, and smaller-model quality. Fine for titles/chapter flags; not the
primary writer.

### Swift client sketch

```swift
struct ProviderConfig { var baseURL: URL; var modelID: String; var apiKey: String /* Keychain */ }
enum NotesError { case missingSessionGo, unauthorized, freeLimit(retryAfter: Int),
                  rateLimited(retryAfter: Int), badJSON, offline }
// POST {baseURL}/chat/completions, Authorization: Bearer <key>,
// non-streaming; if baseURL is a Go URL also send x-opencode-session: <uuid>
// and User-Agent: iconiq/0.1 (see terms warning — Go is best-effort only).
// Map 400+MissingSessionID / 401 / 429+FreeUsageLimitError | Retry-After
// to the cases above; advance watermark ONLY after a validated patch applies.
```

---

## Risks

1. **Go terms vs. lecture traffic (highest risk if you depend on Go).** Go is
   for “coding agents that produce similar types of requests”, monitors abuse,
   requires session header + own UA, and validated clients are coding tools.
   A notes app sending summarisation patches may be throttled/blocked as
   non-coding traffic without notice. Mitigation: Zen paid (or OpenRouter/
   Groq/Cerebras/direct) as the default; Go = unsupported best-effort.
2. **Free models are not a safe default.** Zen free chat “require OpenCode”
   (live-verified 429 from a non-OpenCode client) and most free models retain
   and/or train on your data during the free period (quotes above). Nemotron
   frees: “do not submit personal or confidential data”. Mitigation: paid
   zero-retention models by default; per-model terms shown in UI; free models
   opt-in only.
3. **Retention even when paid.** OpenAI/Anthropic/xAI-backed models retain
   30 days, Google up to 55 days, for abuse monitoring (Zen Privacy). “Zero
   retention” on Zen is the general rule *with those provider exceptions* —
   read the per-model line, don't trust the word “paid”.
4. **Models/prices/discounts churn.** 117 Zen / 37 Go models at check time,
   time-limited discounts and “limited time” frees, deprecated-model table
   with monthly removals. Mitigation: fetch `/v1/models`, cache, fall back to
   a built-in allowlist; never hard-code a single model ID as the only option.
5. **Unverified surface.** Streaming event formats, tool-call fidelity through
   translation, `opencode.allowance` shape, and the inference API reference
   page could not be verified (JS-rendered page; no authenticated call made).
   Mitigation: v1 uses only non-streaming Chat Completions + tolerant JSON
   decode, which is the most portable subset.
6. **Key handling on iOS.** BYOK means the key lives on the user's phone:
   Keychain-only storage, never in logs/analytics/crash reports, never sent
   to any host except the configured provider base URL. A leaked key spends
   the user's Console credit (Zen) or Go allowance.
7. **App Store / privacy labelling.** Sending lecture transcripts to a cloud
   LLM is data collection requiring privacy disclosure; recording lectures
   also implicates consent laws depending on jurisdiction (**unverified**
   legal advice — get real advice before shipping).
8. **On-device fallback coverage.** Foundation Models needs iOS 26+ and an
   Apple-Intelligence-eligible device with the model downloaded and enabled;
   `.unavailable` has three distinct causes. Treat it as enhancement, never
   the only path.

---

## Sources

OpenCode (primary, opened 2026-12-10):

- Zen / Console models, endpoints, pricing, free models, privacy:
  https://opencode.ai/docs/zen/
- Go, plans/limits/endpoints/privacy/where-can-I-use-it:
  https://opencode.ai/docs/go/
- Go console page (FAQ incl. session-ID requirement, per-model limits):
  https://opencode.ai/console/go
- Providers (custom OpenAI-compatible config, packages):
  https://opencode.ai/docs/providers/
- Models endpoints (fetched unauthenticated, 200): `GET https://opencode.ai/inference/v1/models`,
  `GET https://opencode.ai/inference/go/v1/models`
- Unauthenticated probes (documented in §Part 1): Zen chat 429/401, Go chat
  400 `MissingSessionID` / 401 with session header, Go usage 401.
- Linked but not rendered through the scraper (JS app): https://opencode.ai/console/api/inference ,
  https://opencode.ai/console/api/models , https://opencode.ai/console/harnesses
  — marked unverified where relied on.

Hex (primary source code):
- https://github.com/anomalyco/hex — `src/meeting/chapters.rs`,
  `src/meeting/notes.rs` (constants/pass logic quoted above)

Alternatives (provider docs via search):
- OpenRouter OpenAI compatibility: https://openrouter.ai/docs/guides/features/compatibility
- Cerebras OpenAI compatibility: https://inference-docs.cerebras.ai/resources/openai
- Groq base URL `https://api.groq.com/openai/v1`: Groq docs via provider-base-URL listings (marked accordingly)
- Ollama OpenAI compatibility / auth: https://docs.ollama.com/api/openai-compatibility ,
  https://docs.ollama.com/api/authentication

Apple (primary):
- TN3193 context window (4,096 tokens): https://developer.apple.com/documentation/technotes/tn3193-managing-the-on-device-foundation-model-s-context-window
- Managing the context window: https://developer.apple.com/documentation/foundationmodels/managing-the-context-window
- Availability/unavailable reasons: https://developer.apple.com/documentation/foundationmodels/systemlanguagemodel/availability-swift.enum/unavailablereason
- Detecting available models: https://developer.apple.com/documentation/foundationmodels/detecting-available-apple-foundation-models

Granola-pattern references (secondary/product, for design pattern only):
- Granola enhance-after-meeting model: https://www.granola.ai/blog/can-ai-listen-to-a-meeting-and-take-notes
- Clones checked: https://github.com/cstillick/meeting-notes-app ,
  https://github.com/alnutile/vibe-code-granola ,
  https://github.com/fastrepl/anarlog , https://github.com/conrad-vanl/parfait ,
  https://github.com/Sane219/meeting-copilot

**Tooling note:** Firecrawl MCP (`firecrawl_scrape`/`firecrawl_search` via the
Code Mode `execute` tool) was used for the OpenCode docs and initial searches.
Firecrawl's keyless free tier hit its rate limit mid-task
(“You've hit Firecrawl's keyless free tier rate limit”), after which the
built-in `websearch`/`webfetch` tools and direct unauthenticated `fetch`
calls (in Code Mode) were used for the remaining sources. No other file in
this project was written.
