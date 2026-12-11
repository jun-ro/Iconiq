# Third-party notices

## FluidAudio

- Used by: `IconiqSpeech` (speech-to-text and diarization).
- Version: 0.18.6, pinned exactly, with only the `Diarizer` trait enabled.
- Repository: https://github.com/FluidInference/FluidAudio
- License: Apache License, Version 2.0.

The full license text is in the FluidAudio repository.

## Hex cleanup tagger (code and model)

- Used by: `IconiqCleanup` (on-device filler/stutter hiding).
- Repository: https://github.com/anomalyco/hex
- Model release: `model-cleanup-tagger-3`, asset `HexCleanupTagger-3-macos.zip`
  (30,444,561 bytes, SHA-256
  `7fe0c6d2d0330ad0ed7ceaf82c518cef4c04b12b28dfd12490a7dca9cdc1f603`,
  verified against the downloaded file, the release digest, and Hex's
  `docs/cleanup-v3-runtime.md`).
- License: MIT (Hex code).

Adapted files (renamed/restricted to hiding only; no Hex name, logo,
character or assets are used):

- `ios/HEXMobile/CleanupV3/BpeTokenizer.swift` → `CleanupBpeTokenizer.swift`
- `ios/HEXMobile/CleanupV3/CleanupV3Atoms.swift` → `CleanupAtoms.swift`
- `ios/HEXMobile/CleanupV3/CleanupV3Config.swift` → `CleanupConfig.swift`
- `ios/HEXMobile/CleanupV3/CleanupV3CRF.swift` → `CleanupCRF.swift`
  (action CRF only; the span CRF is not ported)
- `ios/HEXMobile/CleanupV3/CleanupV3Safety.swift` → `CleanupSafety.swift`,
  plus `norm` from `CleanupV3ITN.swift`
- `ios/HEXMobile/CleanupV3/CleanupV3Engine.swift` → `CleanupTagger.swift`
  (inference, windowing and `.cpuOnly` loading; the action-decoding half of
  `CleanupV3Render.swift` is adapted there too)
- `ios/HEXMobile/CleanupV3/CleanupV3Archive.swift` → `CleanupZipArchive.swift`
  (single-root variant)
- `ios/HEXMobile/CleanupV3/CleanupV3ModelStore.swift` → `CleanupModelStore.swift`
  and `CleanupInstaller.swift`
- `ios/HEXMobile/CleanupV3/CleanupV3Download.swift` → cellular gating in
  `CleanupInstaller.swift`
- `ios/HEXShared/OnceGate.swift` → `CleanupOnceGate.swift`
- `ios/HEXMobileTests/CleanupV3Tests.swift` → golden-case fixtures in
  `CleanupCoreTests.swift`, `CleanupTaggerTests.swift` and
  `CleanupZipAndInstallerTests.swift` (rewritten for Iconiq's contracts)

Not ported, deliberately: `CleanupV3Render.swift` punctuation/case readout,
`CleanupV3Post.swift`, `CleanupV3ITN.swift`, `CleanupV3DeveloperITN.swift`
and `CleanupV3Clock.swift`. Those rewrite or insert words; Iconiq only
hides words. Their heads are still validated for shape and finiteness.

Base model — conflicting sources, recorded plainly: Hex's release page for
`model-cleanup-tagger-3` and the `backbone` field inside the downloaded
bundle's `runtime.json` both name `jhu-clsp/ettin-encoder-32m` (the release
page calls it Apache-2.0). Hex's own `THIRD_PARTY_NOTICES.md` instead says
the tagger was fine-tuned from Answer.AI's `ModernBERT-base` (Apache-2.0).
Both facts are stated here because the evidence in the release conflicts;
Iconiq could not resolve which base model produced the shipped weights.
Both are claimed Apache-2.0 by their sources. The fine-tune itself is
Hex's, distributed under the terms of the release above.

MIT License

Copyright (c) 2026 Christopher Langton

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

## KaTeX

- Used by: `IconiqMedia` (equation tiles only, rendered in a fixed offline `WKWebView` template).
- Version: 0.16.11, pinned. Bundled files: `katex.min.js`, `katex.min.css`, the woff2 fonts under
  `fonts/`, and `LICENSE.txt` from the KaTeX repository.
- Repository: https://github.com/KaTeX/KaTeX
- License: MIT License (code); fonts are under the SIL Open Font License 1.1 as stated in the
  KaTeX repository. See `Packages/IconiqKit/Sources/IconiqMedia/KaTeX/LICENSE.txt`.
