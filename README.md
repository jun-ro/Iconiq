# Iconiq

Iconiq is a native iPhone app for lectures. It records a lecture, writes the words down on the
phone itself, makes notes while you listen, and turns the finished lecture into a short teaching
video with pictures.

- **Speech stays on the phone.** The default model is Nemotron Streaming (English, about 600 MB,
  downloaded once). Speakers are told apart, and one voice can be put in focus.
- **Notes use a provider you choose**, such as OpenCode Go, with your own key. Only text is sent,
  never sound.
- **Videos are drawn and spoken on the phone.** The provider only plans the scenes.
- **Finished sessions can be copied** to a computer over Tailscale or to Google Drive. See
  `docs/sync-setup.md`.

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

Every part is built and connected, and each build runs the tests and makes one real lesson video
in the simulator. These still need proof on a real iPhone: speech speed and accuracy, heat and
battery in long lectures, recording with the screen locked, and finishing a video in the
background. `docs/ARCHITECTURE.md` explains the design.
