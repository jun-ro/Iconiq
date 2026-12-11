# Iconiq — build & sideload research (05)

Date: 2026-12-10. Method: Firecrawl MCP was rate-limited on first use (keyless free tier), so all
sources below were fetched with the built-in websearch/webfetch tools directly from primary pages
(GitHub runner-images readmes + Docs, Apple Developer help/documentation, AltStore/SideStore docs,
GitHub release APIs). Versions were read from those pages/releases, not recalled. Anything not
verified on a real runner/device is marked **unverified**.

---

## 1. Recommendation (TL;DR)

| Decision | Choice |
|---|---|
| Runner label | **`macos-26`** (arm64, currently also `macos-latest`; **do not** use `macos-latest`, it moves) |
| Xcode | **26.6** (build 17F113, default on that image) — pin it explicitly, never rely on the default |
| Project generation | **XcodeGen 2.49.1** (current release, 2026-12-10) generating `Iconiq.xcodeproj` from committed `project.yml`; `.xcodeproj` itself is **gitignored** |
| Deployment target | **iOS 17.0** (in template below) — well below the SDK, so iOS 16.1+ features (Live Activities) work while older phones are not excluded. Raise only if a specific API forces it |
| Simulator for tests/screenshots | iOS **26.5** runtime, **iPhone 17** (present on `macos-26` image) |
| Signing in CI | None at build time (`CODE_SIGNING_ALLOWED=NO` …) → unsigned `.app` → `Payload/Iconiq.app` zip = `.ipa`. Optional ad-hoc entitlement "carrier" step included (see §4.4) |
| Distribution | GitHub Release on `v*` tag (softprops/action-gh-release v3) + AltStore **Source JSON** hosted on GitHub Pages, `downloadURL` pointing at the release asset |
| Repository must stay **public** | Standard macOS runners are free + unlimited on public repos; private would bill macOS minutes |

Why not the shiny `xcode-27` label? It exists and is GA (Xcode 27.1 default / 27.2 available,
Nov 2026), but it is brand-new, targets iOS 27 simulators you don't need, and XcodeGen 2.49.1 only
just gained experimental support for Xcode 27's new project format. `macos-26` + Xcode 26.6 is the
mature, boring choice; revisit `xcode-27` when you actually need an iOS 27 SDK API.

---

## 2. GitHub-hosted macOS runners (verified 2026-12-10)

Source: <https://docs.github.com/en/actions/reference/runners/github-hosted-runners> and the
`actions/runner-images` readmes linked there.

### 2.1 Labels, hardware, cost

| Workflow label | Arch | CPU | RAM | SSD | Notes |
|---|---|---|---|---|---|
| `macos-26`, `macos-latest` | arm64 | 3 (M1) | 7 GB | 14 GB | `macos-latest` **is** `macos-26` since June 2026 |
| `xcode-27` | arm64 | 3 (M1) | 7 GB | 14 GB | macOS 27 image, Xcode 27.x |
| `macos-15` | arm64 | 3 (M1) | 7 GB | 14 GB | Deprecation begins 2026-08-02, fully unsupported 2027-11-29 (runner-images announcement) |
| `macos-15-intel`, `macos-26-intel` | Intel | 4 | 14 GB | 14 GB | Only these have a static UDID; slower, avoid |

Public repositories: *"Use of the standard GitHub-hosted runners is free and unlimited on public
repositories."* (GitHub Docs, fetched above.) No minute budget to manage — but keep the repo public.

Private repos (for reference if that ever changes): macOS billed as SKU `actions_macos` at
**$0.062/min**, minutes rounded up per job
(<https://docs.github.com/en/billing/reference/actions-runner-pricing>). No multiplier table is
published on that page today — treat any "10×" folklore as unverified.

### 2.2 `macos-26` image (20261130.0538.1, macOS 26.7.2)

- **Xcode:** 26.6 **(default)**, 26.5, 26.4.1, 26.3, 26.2, 26.1.1, 26.0.1
  (`/Applications/Xcode_26.6.app` etc., selected via `DEVELOPER_DIR` or setup-xcode)
- **iOS SDKs:** `iphoneos26.0` … `iphoneos26.5`; simulator SDKs `iphonesimulator26.0/26.1/26.2/26.4/26.5`
- **Installed iOS simulators:** iOS 26.2 (iPhone 16e, 17, 17 Pro, 17 Pro Max, Air, iPads…),
  iOS 26.4.1 (iPhone 17 family…), **iOS 26.5 (iPhone 17, 17 Pro, 17 Pro Max, 17e, Air, iPad (A16),
  iPad Air 11"/13" (M4), iPad mini (A17 Pro), iPad Pro 11"/13" (M5))**
- **Preinstalled:** Xcbeautify **3.2.1**, SwiftFormat 0.64.7, Fastlane 2.242.0, jq 1.8.2, gh 2.106.0,
  Xcode Command Line Tools 26.6
- (readme: <https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md>)

### 2.3 `xcode-27` image (20261123.0387.2, macOS 27.0.1) — for later

- **Xcode:** 27.2, **27.1 (default)**, 27.0 · **iOS SDKs:** iphoneos/iphonesimulator 27.0, 27.1, 27.2
- **Simulators:** iOS 27.0 + 27.2 (iPhone 17, 17e, **18 Pro, 18 Pro Max**, Air, iPhone Duo on 27.1/27.2…)
- (readme: <https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md>)

### 2.4 `macos-15` image (still usable, retiring)

- Xcode 16.4 (default) + 16.0–16.3, 26.0.1–26.3; iOS 18.0–18.6 + 26.0–26.2 SDKs; simulators for
  iOS 18.5/18.6 (iPhone 16 family, SE 3rd gen…) and 26.x. Only relevant if you must test on an
  iOS 18 simulator — you normally don't: a 26.5 simulator runs a 17.0-target app fine.

---

## 3. Keeping the project editable from Windows: XcodeGen (chosen)

Options considered:

| Approach | Verdict |
|---|---|
| Hand-committed `.xcodeproj/project.pbxproj` | ❌ Huge merge-conflict-prone text file; coding agents on Windows *can* edit it, but every file add touches it |
| Xcode file-system-synchronized groups only (Xcode 16+) | ⚠️ Removes most pbxproj churn, but build settings/target structure still live in pbxproj and there's no single readable spec |
| Tuist | ⚠️ Powerful, but a Swift-based build system with its own cloud/caching concepts — overkill and heavier for one dev + agents; new lock-in |
| **XcodeGen + `type: syncedFolder`** | ✅ `project.yml` is the only hand-edited project file (plain YAML, diffable, agent-friendly on Windows); folder contents are picked up automatically by synchronized folders; CI regenerates the identical project |

XcodeGen facts (verified): latest release **2.49.1** (2026-12-10,
<https://github.com/yonaskolb/XcodeGen/releases/tag/2.49.1>), ships `xcodegen.artifactbundle.zip`
(sha256 `ff0f3260…e27529`, from the GitHub release API) and `xcodegen.zip`. Homebrew carried 2.49.0
(verified 2026-11-26 via pkg.so) — brew may lag a patch release, hence `minimumXcodeGenVersion`
in the spec below. XcodeGen 2.49.x supports `syncedFolder` sources (Xcode 16 synchronized groups)
and warns on unknown spec keys (so typos surface). Its docs:
<https://github.com/yonaskolb/XcodeGen/blob/master/Docs/ProjectSpec.md>

Rules that make this work with a Windows-only dev:

1. Commit `project.yml` + all sources. **Gitignore** `Iconiq.xcodeproj/`, `build/`, `*.xcresult/`.
2. Windows agents only ever create/edit `.swift` files inside the synced folders and edit
   `project.yml` — no pbxproj edits, ever.
3. CI runs `xcodegen generate` right before building (§5), so the generated project is never stale.
4. Pin `options.projectFormat: xcode26_3` (verified accepted by XcodeGen 2.49.1). Do **not** use
   the experimental Xcode 27 `xcproj` JSON format yet (**unverified** in this setup).

### 3.1 Ready-to-use `project.yml`

Place at repo root. Bundle IDs are placeholders — pick a reverse-DNS you will keep forever
(re-signing rewrites the team prefix, but the bundle ID *suffix* is your app's identity in
AltStore sources). The optional widget target is included because Live Activities need it;
delete that target + the dependency line if you don't ship one (each `.appex` costs one weekly
App ID when sideloading, §6).

```yaml
# project.yml — single source of truth for Iconiq.xcodeproj (generated, never hand-edited)
name: Iconiq

options:
  minimumXcodeGenVersion: 2.49.0
  projectFormat: xcode26_3
  xcodeVersion: "26.6"
  deploymentTarget:
    iOS: "17.0"

settings:
  base:
    SWIFT_VERSION: "6.0"
    MARKETING_VERSION: "1.0.0"        # CI overrides from the git tag
    CURRENT_PROJECT_VERSION: "1"      # CI overrides from run_number
    ENABLE_BITCODE: "NO"
    IPHONEOS_DEPLOYMENT_TARGET: "17.0"

targets:
  Iconiq:
    type: application
    platform: iOS
    deploymentTarget: "17.0"
    sources:
      - path: Iconiq
        type: syncedFolder            # new .swift files need no project edit
    dependencies:
      - target: IconiqWidget          # remove if no widget/Live Activity
    info:
      path: Iconiq/Info.plist
      properties:
        CFBundleDisplayName: Iconiq
        NSMicrophoneUsageDescription: "Iconiq uses the microphone to record audio."
        UIBackgroundModes: [audio]    # background audio (see capability table)
        NSSupportsLiveActivities: true
        UISupportedInterfaceOrientations: [UIInterfaceOrientationPortrait]
    entitlements:
      path: Iconiq/Iconiq.entitlements
      properties:
        com.apple.security.application-groups:
          - group.com.example.iconiq
        keychain-access-groups:
          - "$(AppIdentifierPrefix)com.example.iconiq"
        # May be dropped by SideStore on free IDs (bug #1616) — harmless if dropped:
        com.apple.developer.kernel.increased-memory-limit: true
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.example.iconiq
        PRODUCT_NAME: Iconiq
        TARGETED_DEVICE_FAMILY: "1"   # iPhone
        SWIFT_VERSION: "6.0"
        GENERATE_INFOPLIST_FILE: "NO" # Info.plist is generated from `info:` above
        CODE_SIGN_STYLE: Manual
        CODE_SIGNING_ALLOWED: "NO"    # CI builds unsigned on purpose; sideloader re-signs
        CODE_SIGNING_REQUIRED: "NO"
        CODE_SIGN_IDENTITY: ""

  IconiqWidget:
    type: app-extension
    platform: iOS
    deploymentTarget: "17.0"
    sources:
      - path: IconiqWidget
        type: syncedFolder
    info:
      path: IconiqWidget/Info.plist
      properties:
        CFBundleDisplayName: Iconiq Widget
        NSExtension:
          NSExtensionPointIdentifier: com.apple.widgetkit-extension
    entitlements:
      path: IconiqWidget/IconiqWidget.entitlements
      properties:
        com.apple.security.application-groups:
          - group.com.example.iconiq
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.example.iconiq.widget
        PRODUCT_NAME: IconiqWidget
        SWIFT_VERSION: "6.0"
        GENERATE_INFOPLIST_FILE: "NO"
        CODE_SIGN_STYLE: Manual
        CODE_SIGNING_ALLOWED: "NO"
        CODE_SIGNING_REQUIRED: "NO"
        CODE_SIGN_IDENTITY: ""

  IconiqTests:
    type: bundle.unit-test
    platform: iOS
    deploymentTarget: "17.0"
    sources:
      - path: IconiqTests
        type: syncedFolder
    dependencies:
      - target: Iconiq
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.example.iconiq.tests
        GENERATE_INFOPLIST_FILE: "YES"
        TEST_HOST: "$(BUILT_PRODUCTS_DIR)/Iconiq.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/Iconiq"

schemes:
  Iconiq:
    build:
      targets:
        Iconiq: all
        IconiqWidget: all
    test:
      targets: [IconiqTests]
    run:
      config: Debug
    archive:
      config: Release
```

Notes: add SPM packages under a top-level `packages:` map and list them in a target's
`dependencies:` (`- package: <name>`); commit the generated
`Iconiq.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` after first resolve
so CI caches are keyed on it. Optional widget files that must reach the device (e.g. shared
`AppGroupStore.swift`) should live in a shared folder added as a source to **both** targets.

Suggested `.gitignore` additions: `Iconiq.xcodeproj/`, `build/`, `*.xcresult/`, `*.ipa`,
`Payload/`, `screenshots/`, `.build/`.

---

## 4. Build, test, screenshot commands (what the workflow runs)

### 4.1 Unit tests on the simulator

```bash
set -o pipefail
xcodebuild test \
  -project Iconiq.xcodeproj -scheme Iconiq \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.5' \
  -derivedDataPath build \
  -resultBundlePath TestResults.xcresult \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  2>&1 | tee xcodebuild-test.log | xcbeautify --format github-actions

# Machine-readable summary for the job page (Xcode 26 form; the old
# `xcresulttool get --legacy` spelling is deprecated):
xcrun xcresulttool get test-results summary --path TestResults.xcresult
```

- `xcbeautify` is **preinstalled (3.2.1)** on the `macos-26` image (§2.2) — no install step needed,
  and `--format github-actions` turns errors/warnings into clickable annotations.
- Always upload the `.xcresult` bundle as an artifact on failure (workflow does this with
  `if: always()`); `xcresulttool get test-results summary` output goes to `$GITHUB_STEP_SUMMARY`.
- **SPM caching:** cache `~/Library/Caches/org.swift.swiftpm` + `build/SourcePackages`, keyed on
  `hashFiles('**/Package.resolved', 'project.yml')` with an OS prefix restore-key. Caching all of
  DerivedData is **unverified**/risky (stale module maps) — don't.

### 4.2 Unsigned device build → `.ipa`

```bash
set -o pipefail
xcodebuild archive \
  -project Iconiq.xcodeproj -scheme Iconiq \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath build/Iconiq.xcarchive \
  CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  MARKETING_VERSION="${VERSION}" CURRENT_PROJECT_VERSION="${BUILD}" \
  2>&1 | tee xcodebuild-archive.log | xcbeautify --format github-actions

APP="build/Iconiq.xcarchive/Products/Applications/Iconiq.app"
codesign -d --entitlements :- "$APP" 2>/dev/null || true   # sanity check (see 4.4)
mkdir -p Payload
cp -R "$APP" Payload/
zip -qr Iconiq.ipa Payload           # .ipa is just a zip whose root contains Payload/
```

A pure "archive, zip Payload" unsigned IPA is the widely used CI approach (multiple public
templates use exactly `CODE_SIGNING_ALLOWED=NO` + `Payload` zip). If a future Xcode ever refuses
`archive` without signing, fall back to `xcodebuild build` with the same flags and zip
`build/Build/Products/Release-iphoneos/Iconiq.app` — **unverified fallback**, not needed today.

### 4.3 Simulator screenshots / video for design review

The app needs a screenshot mode: if launched with `--screenshot-test`, seed demo data and jump
to a known screen (tiny snippet, app side):

```swift
if ProcessInfo.processInfo.arguments.contains("--screenshot-test") {
    // seed demo data / navigate to the screen under review
}
```

```bash
UDID=$(xcrun simctl list devices available -j | jq -r '
  [.devices | to_entries[] | select(.key | test("iOS-26-5$")) | .value[]
   | select(.name == "iPhone 17" and .isAvailable == true)][0].udid')

xcrun simctl boot "$UDID"
xcrun simctl bootstatus "$UDID" -b                       # wait until booted
xcrun simctl status_bar "$UDID" override \
  --time "9:41" --batteryState charged --batteryLevel 100 \
  --wifiBars 3 --cellularBars 4 --dataNetwork wifi       # clean status bar

SIMAPP="build-sim/Build/Products/Debug-iphonesimulator/Iconiq.app"   # from a sim build (§5)
xcrun simctl install "$UDID" "$SIMAPP"

for mode in light dark; do
  xcrun simctl ui "$UDID" appearance "$mode"
  xcrun simctl launch "$UDID" com.example.iconiq --screenshot-test
  sleep 6   # **unverified timing** — poll for an app-written marker file if flaky
  xcrun simctl io "$UDID" screenshot --type=png "screenshots/${mode}.png"
  xcrun simctl terminate "$UDID" com.example.iconiq || true
done

# Optional short video (Ctrl-C semantics emulated with INT):
xcrun simctl io "$UDID" recordVideo "screenshots/demo.mov" &
REC=$!; sleep 10; kill -INT "$REC"; wait "$REC" || true
```

`simctl io screenshot`, `recordVideo`, `status_bar override`, and `ui appearance` are documented
simctl subcommands (Apple man pages / simulator docs); exact flag availability on this image is
**unverified** until first run — the job uploads whatever landed in `screenshots/` with
`if-no-files-found: warn` so a flag change degrades gracefully instead of failing the build.

### 4.4 The entitlement-carrier caveat (important)

Sideloaders that re-sign decide which capabilities to enable on the App ID by reading the
entitlements **embedded in the binary's code signature**. A fully unsigned binary has none, so
App Groups / increased-memory can silently vanish (this is precisely SideStore issue #1616, §6).
Mitigation used by several projects: ad-hoc sign the binaries *with* the generated `.entitlements`
files before zipping (`codesign --sign -` needs no certificate). The workflow includes this as a
single step you can toggle; it is marked **unverified** end-to-end because no device test was
possible for this report — verify on your phone with the first release, then keep it if AltStore
accepts the IPA (if AltStore's permission check rejects it, ship the pure-unsigned IPA instead
and accept losing those two entitlements).

---

## 5. Ready-to-use workflow (`.github/workflows/build.yml`)

Action majors verified against GitHub release APIs on 2026-12-10: `actions/checkout` v7.0.1 →
`@v7`; `actions/upload-artifact` v7.0.2 → `@v7`; `actions/cache` v6.1.0 → `@v6`;
`softprops/action-gh-release` v3.0.5 → `@v3`; `maxim-lobanov/setup-xcode` v1.7.0 → `@v1`.

```yaml
name: Build and Release

on:
  push:
    branches: [main]
    tags: ["v*.*.*"]
  pull_request:
  workflow_dispatch:

permissions:
  contents: write        # only needed to publish the Release on tags

concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: ${{ !startsWith(github.ref, 'refs/tags/') }}

env:
  SCHEME: Iconiq
  PROJECT: Iconiq.xcodeproj
  XCODE_VERSION: "26.6"
  SIMULATOR_NAME: "iPhone 17"
  SIMULATOR_OS: "26.5"
  BUNDLE_ID: com.example.iconiq

jobs:
  build:
    runs-on: macos-26
    timeout-minutes: 60
    steps:
      - uses: actions/checkout@v7

      - uses: maxim-lobanov/setup-xcode@v1
        with:
          xcode-version: ${{ env.XCODE_VERSION }}

      - name: Install XcodeGen and generate project
        run: |
          brew install xcodegen
          xcodegen --version
          xcodegen generate --spec project.yml
          xcodebuild -version
          xcrun simctl list devices available | head -40

      - name: Cache Swift Packages
        uses: actions/cache@v6
        with:
          path: |
            ~/Library/Caches/org.swift.swiftpm
            build/SourcePackages
          key: ${{ runner.os }}-spm-${{ hashFiles('**/Package.resolved', 'project.yml') }}
          restore-keys: |
            ${{ runner.os }}-spm-

      - name: Resolve packages
        run: xcodebuild -resolvePackageDependencies -project "$PROJECT" -scheme "$SCHEME"

      - name: Unit tests (iOS Simulator)
        run: |
          set -o pipefail
          xcodebuild test \
            -project "$PROJECT" -scheme "$SCHEME" \
            -destination "platform=iOS Simulator,name=${SIMULATOR_NAME},OS=${SIMULATOR_OS}" \
            -derivedDataPath build \
            -resultBundlePath TestResults.xcresult \
            CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
            2>&1 | tee xcodebuild-test.log | xcbeautify --format github-actions

      - name: Test summary
        if: always()
        run: |
          if [ -d TestResults.xcresult ]; then
            { echo '## Tests'; echo '```json';
              xcrun xcresulttool get test-results summary --path TestResults.xcresult || true;
              echo '```'; } >> "$GITHUB_STEP_SUMMARY"
          fi

      - name: Upload test results
        if: always()
        uses: actions/upload-artifact@v7
        with:
          name: test-results
          path: |
            TestResults.xcresult
            xcodebuild-test.log
          if-no-files-found: warn
          retention-days: 14

      - name: Build for simulator (screenshots)
        run: |
          set -o pipefail
          xcodebuild build \
            -project "$PROJECT" -scheme "$SCHEME" \
            -sdk iphonesimulator \
            -destination "platform=iOS Simulator,name=${SIMULATOR_NAME},OS=${SIMULATOR_OS}" \
            -derivedDataPath build-sim \
            CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
            2>&1 | tee xcodebuild-sim.log | xcbeautify --format github-actions

      - name: Simulator screenshots
        continue-on-error: true   # design-review aid only; never fail the build on it
        run: |
          mkdir -p screenshots
          UDID=$(xcrun simctl list devices available -j | jq -r \
            --arg n "$SIMULATOR_NAME" --arg os "$SIMULATOR_OS" '
            [.devices | to_entries[]
             | select(.key | test("iOS-" + ($os | gsub("\\."; "-")) + "$"))
             | .value[] | select(.name == $n and .isAvailable == true)][0].udid')
          echo "UDID=$UDID"
          xcrun simctl boot "$UDID" || true
          xcrun simctl bootstatus "$UDID" -b
          xcrun simctl status_bar "$UDID" override \
            --time "9:41" --batteryState charged --batteryLevel 100 \
            --wifiBars 3 --cellularBars 4 --dataNetwork wifi || true
          xcrun simctl install "$UDID" \
            "build-sim/Build/Products/Debug-iphonesimulator/Iconiq.app"
          for mode in light dark; do
            xcrun simctl ui "$UDID" appearance "$mode" || true
            xcrun simctl launch "$UDID" "$BUNDLE_ID" --screenshot-test || true
            sleep 6
            xcrun simctl io "$UDID" screenshot --type=png "screenshots/${mode}.png" || true
            xcrun simctl terminate "$UDID" "$BUNDLE_ID" || true
          done
          xcrun simctl io "$UDID" recordVideo "screenshots/demo.mov" &
          REC=$!; sleep 10; kill -INT "$REC" || true; wait "$REC" || true

      - name: Upload screenshots
        if: always()
        uses: actions/upload-artifact@v7
        with:
          name: screenshots
          path: screenshots/
          if-no-files-found: warn
          retention-days: 14

      - name: Archive unsigned device build
        run: |
          set -o pipefail
          VERSION="${GITHUB_REF_NAME#v}"
          [ "$VERSION" = "${GITHUB_REF_NAME}" ] && VERSION="0.0.0"
          xcodebuild archive \
            -project "$PROJECT" -scheme "$SCHEME" \
            -configuration Release \
            -destination 'generic/platform=iOS' \
            -archivePath build/Iconiq.xcarchive \
            CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
            MARKETING_VERSION="$VERSION" \
            CURRENT_PROJECT_VERSION="${{ github.run_number }}" \
            2>&1 | tee xcodebuild-archive.log | xcbeautify --format github-actions

      # Optional but recommended: embed entitlement requests via an ad-hoc signature so
      # sideloaders re-enable App Groups / increased-memory on the App ID (see §4.4).
      # **unverified** end-to-end — delete this step if AltStore rejects the carrier IPA.
      - name: Ad-hoc entitlement carrier (optional)
        run: |
          APP="build/Iconiq.xcarchive/Products/Applications/Iconiq.app"
          for appex in "$APP/PlugIns"/*.appex; do
            BIN=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$appex/Info.plist")
            codesign --force --sign - --entitlements IconiqWidget/IconiqWidget.entitlements "$appex/$BIN" || true
          done
          codesign --force --sign - --entitlements Iconiq/Iconiq.entitlements "$APP/Iconiq" || true
          codesign -d --entitlements :- "$APP" 2>/dev/null || true

      - name: Package unsigned IPA
        run: |
          APP="build/Iconiq.xcarchive/Products/Applications/Iconiq.app"
          mkdir -p Payload
          cp -R "$APP" Payload/
          zip -qr Iconiq.ipa Payload
          ls -lh Iconiq.ipa

      - name: Upload IPA artifact
        uses: actions/upload-artifact@v7
        with:
          name: Iconiq-ipa
          path: Iconiq.ipa
          retention-days: 30

      - name: Publish GitHub Release
        if: startsWith(github.ref, 'refs/tags/v')
        uses: softprops/action-gh-release@v3
        with:
          files: Iconiq.ipa
          generate_release_notes: true
```

Notes: on `pull_request` from forks the `contents: write` token is read-only — the release step
is tag-gated so this is harmless. `brew install xcodegen` prints its version in the log; the spec's
`minimumXcodeGenVersion` makes a too-old brew fail loudly instead of silently generating wrongly.

---

## 6. Free Apple ID limits & capabilities

Apple's own numbers (Personal Team): **10 App IDs, expiring after 7 days; 3 devices, expiring
after 7 days; 3 installed apps per device; provisioning profiles expire 7 days from issuance**
(<https://developer.apple.com/help/account/basics/about-your-developer-account/>).
SideStore states the same from the user side: 3 apps at a time **including SideStore itself**,
10 different App IDs per week (<https://docs.sidestore.io/docs/faq>).
AltStore adds the mechanism: *"a certain number of App IDs … which depends on the number of app
extensions each app contains. You can only register up to 10 App IDs at a time, but each App ID
expires after one week"* (<https://faq.altstore.io/altstore-classic/app-ids>) — so Iconiq + one
widget = **2 App IDs per install week**, and reinstalling under a mangled bundle ID burns more.

Apple's "Supported capabilities (iOS)" table
(<https://developer.apple.com/help/account/reference/supported-capabilities-ios/>) marks, for the
free "Apple Developer" column: App Groups ✔, Background modes ✔, Data protection ✔, HealthKit ✔,
HomeKit ✔, Inter-App Audio ✔, **Keychain sharing ✔**, Maps ✔ — and blank (unavailable):
Push notifications, iCloud, Associated domains, Sign in with Apple, Network extensions,
Personal VPN, App Attest, Game Center. (Checkmarks were extracted from the page DOM by a prior
research pass and corroborated by Borel's Nov-2026 summary of the same table,
<https://borel.one/guides/free-apple-id-vs-developer-program>; the checkmark glyphs do not survive
plain markdown fetching, so treat the ✔/blank split as **high-confidence but indirectly verified**.)

| Capability | Free Apple ID? | Detail / caveat |
|---|---|---|
| **Background audio** (`UIBackgroundModes: [audio]`) | ✅ Yes | "Background modes" is ✔ for free accounts (Apple table above). It's an Info.plist declaration, not a server-granted entitlement — nothing for the sideloader to register. |
| **Microphone** (`NSMicrophoneUsageDescription`) | ✅ Yes | Privacy permission only; no entitlement/App ID capability involved. Must be listed in the AltStore source `appPermissions.privacy` or AltStore refuses install (§7). |
| **Live Activities + widget extension** | ⚠️ Works via re-signing, costs App IDs | `NSSupportsLiveActivities` + a WidgetKit `.appex`. AltStore/SideStore re-sign the appex and register a **separate App ID for it** (AltStore FAQ above). Expect it to work in AltStore/SideStore; Sideloadly signs PlugIns by default but offers "remove extensions" and its developer's own advice for broken extension IPAs is to remove them — **unverified on device for Iconiq**. The widget dies with the 7-day profile until refresh. |
| **App Groups** | ⚠️ Entitled on paper, fragile in practice | ✔ in Apple's table for free accounts, but the group must be registered/enabled by the sideloader at signing time, group IDs get rewritten per-team (SideStore FAQ notes apps "disappear" after refresh until re-imported under its group ID), and a fully unsigned IPA may carry no entitlement for the sideloader to read (§4.4). Use the carrier step; test data-sharing app↔widget after refresh. **Medium confidence.** |
| **Keychain** | ✅ (own container) / ⚠️ (sharing) | Plain keychain needs nothing special. *Keychain sharing* (`keychain-access-groups`) is ✔ for free in Apple's table, but groups are matched by team+app prefix, which re-signing rewrites — use `$(AppIdentifierPrefix)…` as in §3.1 and test after sideload. **Sharing unverified on device.** |
| **Increased memory** (`com.apple.developer.kernel.increased-memory-limit`) | ⚠️ Tool-dependent | Apple/Xcode Personal Team and **AltStore keep it** on a free account (reported ~3.3 GB → ~6 GB process budget, iPhone 15 Pro Max, iOS 27); **SideStore 0.7.0 drops it** on free IDs — open bug SideStore#1616 with a proposed SideSign fix (fix **unverified** merged/shipped). Include the entitlement (§3.1); don't depend on it under SideStore. |
| **Siri / App Intents** | ✅ App Intents in-app / ❌ legacy SiriKit | Modern **App Intents / App Shortcuts declared in the main app** (Siri, Shortcuts, Spotlight) need no entitlement and no extra App ID — expected to work (Apple docs frame App Intents as the mechanism; **unverified** specifically for a re-signed sideload). The legacy **Siri capability** (`com.apple.developer.siri`, SiriKit domains) is a separate, paid-style capability — do not add that entitlement. |

For contrast, explicitly **not** available free (Apple table): push notifications
(`aps-environment`), iCloud, Sign in with Apple, Associated Domains, Network Extension/VPN,
In-App Purchase. If Iconiq ever needs push, that's a $99/yr Developer Program decision, not a
build-config decision.

### What happens to extensions when re-signing

- **AltStore Classic / SideStore:** registers one App ID + provisioning profile **per bundle**
  (main app + each `.appex`), enables the App-ID features implied by the entitlements it reads,
  rewrites every `CFBundleIdentifier` to the profile's, and signs each binary. Refresh (≤7 days)
  re-signs everything again.
- **Sideloadly:** signs PlugIns by default, with per-extension *removal* options; on free accounts
  it may mangle bundle IDs (its FAQ documents this), which is the classic way extension
  bundle-ID-prefix expectations break. Custom entitlements are a paid/Patreon feature there.
- **Either way:** extensions are *not* stripped by default in AltStore/SideStore — but they're the
  first casualty (by user choice or by breakage) in Sideloadly, and every appex eats your weekly
  10-App-ID budget. Keep the extension count at 1 (the widget) unless a feature truly needs more.

---

## 7. Publishing: GitHub Release + AltStore Source JSON

1. Tag `v1.0.0` → workflow (§5) builds, zips, and attaches `Iconiq.ipa` to a GitHub Release.
   The asset URL is stable:
   `https://github.com/<owner>/Iconiq/releases/download/v1.0.0/Iconiq.ipa`
2. Host the Source JSON somewhere stable — easiest: commit `docs/source.json` and enable GitHub
   Pages (`raw.githubusercontent.com/<owner>/Iconiq/main/docs/source.json` also works as a URL;
   Pages is the conventional choice). **SideStore is fully compatible with AltStore Sources**
   (<https://docs.sidestore.io/docs/advanced/app-sources>).
3. On each release, prepend a new entry to `versions[]` — **order matters**: AltStore treats
   `versions[0]` (first OS-compatible entry) as "latest", regardless of date
   (<https://faq.altstore.io/developers/updating-apps>). No server, no signing of the JSON needed.

Template (current AltStore Classic keys per <https://faq.altstore.io/developers/make-a-source>,
fetched 2026-12-10 — fill `size` from `stat -f%z Iconiq.ipa` on the runner):

```json
{
  "name": "Iconiq",
  "subtitle": "Iconiq releases",
  "description": "Unsigned Iconiq builds, re-signed on-device by your sideloading app.",
  "iconURL": "https://raw.githubusercontent.com/<owner>/Iconiq/main/docs/icon.png",
  "website": "https://github.com/<owner>/Iconiq",
  "nsfw": false,
  "apps": [
    {
      "name": "Iconiq",
      "bundleIdentifier": "com.example.iconiq",
      "developerName": "<Your Name>",
      "subtitle": "Iconiq for iOS",
      "localizedDescription": "Iconiq — sideloaded build.",
      "iconURL": "https://raw.githubusercontent.com/<owner>/Iconiq/main/docs/icon.png",
      "tintColor": "#000000",
      "category": "utilities",
      "versions": [
        {
          "version": "1.0.0",
          "buildVersion": "1",
          "date": "2026-12-10",
          "localizedDescription": "First Iconiq release.",
          "downloadURL": "https://github.com/<owner>/Iconiq/releases/download/v1.0.0/Iconiq.ipa",
          "size": 12345678,
          "minOSVersion": "17.0"
        }
      ],
      "appPermissions": {
        "entitlements": [
          "com.apple.security.application-groups",
          "com.apple.developer.kernel.increased-memory-limit"
        ],
        "privacy": {
          "NSMicrophoneUsageDescription": "Iconiq uses the microphone to record audio."
        }
      }
    }
  ],
  "news": []
}
```

⚠️ `appPermissions` must list **all** entitlements + privacy usage keys in the IPA — AltStore
compares it against the downloaded IPA and refuses to install on mismatch (AltStore docs).
If you ship the ad-hoc carrier (§4.4), the entitlements above must match what's in the binaries;
if you ship pure-unsigned, empty `entitlements` may be required instead — **unverified**, align
with what `codesign -d --entitlements :-` prints for your shipped IPA. Legacy sources also carry
top-level `identifier`/`sourceURL` (older AltStore-Docs format); the current docs fetched here
omit them — including them is **unverified** against the current schema, so omitted above.

---

## 8. Risks

- **7-day expiry is the product's defining constraint.** Profiles expire 7 days after issuance;
  the app won't launch until AltStore/SideStore refreshes it (needs to be alive + periodically
  reachable on local network/Wi-Fi for AltStore, background refresh for SideStore). Every
  extension/widget/Live Activity dies with it. Budget user communication accordingly.
- **Weekly App-ID burn:** 10/week, Iconiq+widget = 2 per fresh bundle ID. Frequent reinstalls,
  bundle-ID mangling (Sideloadly), or a second sideloaded app can exhaust it; recovery is waiting.
- **Entitlement loss is silent.** Unsupported/dropped entitlements typically don't fail install —
  the feature just doesn't work (SideStore#1616 is the canonical example). Test each capability
  *after sideloading*, not just in the simulator.
- **Runner/Xcode drift:** `macos-26` image updates ~weekly; Xcode 26.6 could be removed from a
  future image. The workflow pins via setup-xcode, which errors loudly if 26.6 disappears —
  then bump `XCODE_VERSION` and re-check simulator availability in the new image's readme.
  `macos-15` retires 2027-11-29; `xcode-27` is the eventual successor label.
- **Public repo = public artifacts.** Anyone can download the IPA/source (fine for unsigned
  builds), and PRs from forks get read-only tokens (release step is tag-gated, so OK).
- **AltStore permission-check strictness** (§7) can reject a release after the fact — validate
  the source JSON + IPA pair on a real device before announcing a tag.
- **No push/iCloud/IAP/etc. on free IDs** (§6) — architectural, not fixable in CI.

## 9. Unverified items (explicit list)

- Ad-hoc entitlement carrier step (§4.4/§5) end-to-end on a device — mechanism documented
  (SideStore#1616 discussion, iPASide/AltSign behaviour), not device-tested for Iconiq.
- Live Activities, App-Group sharing app↔widget, keychain sharing, and in-app App Intents
  working specifically after AltStore/SideStore/Sideloadly re-signing with a free ID.
- Exact `simctl` flag behaviour (`status_bar override` cellular fields, `recordVideo` INT
  handling, screenshot timing) on the macos-26 image; workflow degrades gracefully (`warn`).
- Whether current AltStore accepts legacy top-level `identifier`/`sourceURL` keys in a source.
- XcodeGen-generated `xcode26_3`-format project + Swift 6.0 settings building cleanly with
  Xcode 26.6 for code that doesn't exist yet (template is untested against real app sources).
- `brew install xcodegen` exact version at runtime (spec floors it at 2.49.0; latest is 2.49.1).

## 10. Sources

- GitHub hosted runners reference (labels, hardware, public-free rule, arm64 limits):
  <https://docs.github.com/en/actions/reference/runners/github-hosted-runners>
- Runner images readmes: macos-26 arm64
  <https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md> ·
  xcode-27 arm64
  <https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md> ·
  macos-15 arm64
  <https://github.com/actions/runner-images/blob/main/images/macos/macos-15-arm64-Readme.md> ·
  macos-latest→26 announcement <https://github.com/actions/runner-images/issues/14167> ·
  Xcode 27 GA <https://github.com/actions/runner-images/issues/15397>
- Actions pricing (private macOS $0.062/min, SKU `actions_macos`):
  <https://docs.github.com/en/billing/reference/actions-runner-pricing>
- Action releases (majors verified via release APIs): actions/checkout v7.0.1, upload-artifact
  v7.0.2, cache v6.1.0, softprops/action-gh-release v3.0.5, maxim-lobanov/setup-xcode v1.7.0
- XcodeGen 2.49.1 release + assets:
  <https://github.com/yonaskolb/XcodeGen/releases/tag/2.49.1> · spec docs:
  <https://github.com/yonaskolb/XcodeGen/blob/master/Docs/ProjectSpec.md>
- Apple: free-account limits
  <https://developer.apple.com/help/account/basics/about-your-developer-account/> ·
  supported capabilities (iOS)
  <https://developer.apple.com/help/account/reference/supported-capabilities-ios/> ·
  increased-memory-limit entitlement
  <https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.kernel.increased-memory-limit> ·
  App Intents <https://developer.apple.com/documentation/appintents>
- AltStore: make a source <https://faq.altstore.io/developers/make-a-source> · updating apps
  <https://faq.altstore.io/developers/updating-apps> · App IDs
  <https://faq.altstore.io/altstore-classic/app-ids>
- SideStore: FAQ <https://docs.sidestore.io/docs/faq> · app sources
  <https://docs.sidestore.io/docs/advanced/app-sources> · issue #1616 (increased-memory dropped)
  <https://github.com/SideStore/SideStore/issues/1616>
- Secondary corroboration for the Apple capability table split:
  <https://borel.one/guides/free-apple-id-vs-developer-program> (Nov 2026)
