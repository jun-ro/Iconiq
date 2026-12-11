# Third-party notices

## FluidAudio

- Used by: `IconiqSpeech` (speech-to-text and diarization).
- Version: 0.18.6, pinned exactly, with only the `Diarizer` trait enabled.
- Repository: https://github.com/FluidInference/FluidAudio
- License: Apache License, Version 2.0.

The full license text is in the FluidAudio repository.

## KaTeX

- Used by: `IconiqMedia` (equation tiles only, rendered in a fixed offline `WKWebView` template).
- Version: 0.16.11, pinned. Bundled files: `katex.min.js`, `katex.min.css`, the woff2 fonts under
  `fonts/`, and `LICENSE.txt` from the KaTeX repository.
- Repository: https://github.com/KaTeX/KaTeX
- License: MIT License (code); fonts are under the SIL Open Font License 1.1 as stated in the
  KaTeX repository. See `Packages/IconiqKit/Sources/IconiqMedia/KaTeX/LICENSE.txt`.
