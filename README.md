# Iconiq

Iconiq is a native iPhone app for lectures. The idea: it records a lecture on the phone,
transcribes the speech on the device, and then helps turn the transcript into notes and
teaching media.

**Iconiq is early and unfinished.** The app currently shows only a placeholder screen.
The recording, transcription, notes and media modules are being built piece by piece;
see `docs/ARCHITECTURE.md` for the plan and what is decided.

## Getting the app

The app is built unsigned by GitHub Actions. To get a build:

1. Open the **Actions** tab of this repository and pick the latest successful
   **Build** run on `main`.
2. Download the `Iconiq-ipa` artifact. Unzip it to get `Iconiq.ipa`.

Unsigned builds are meant to be re-signed by a sideloading app, for example
[AltStore](https://altstore.io/) or SideStore, using your own free Apple ID.
Releases tagged `v*` also publish the IPA on the GitHub Release page, and update the
AltStore source in `docs/source.json`, which you can add in AltStore to get updates.

A free Apple ID signs apps for 7 days at a time and allows a limited number of apps,
so your sideloader will need to refresh Iconiq regularly.

## Building

Development happens on Windows, so there is no local Xcode. GitHub Actions
(`macos-26`, Xcode 26.6) is the compiler: every push generates the Xcode project from
`project.yml` with XcodeGen, runs the package tests on a simulator, takes simulator
screenshots, and archives an unsigned IPA. See `.github/workflows/build.yml`.

## Status

Nothing in the app works end to end yet. Progress is tracked in the commits and in
`docs/ARCHITECTURE.md`.
