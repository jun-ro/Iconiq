#!/usr/bin/env bash
# Simulator screenshots for every --demo screen. Runs on the macOS CI runner.
#
# Environment:
#   SIMULATOR_NAME  e.g. "iPhone 17"          (default: iPhone 17)
#   SIMULATOR_OS    e.g. "26.5"               (default: 26.5)
#   BUNDLE_ID       app bundle identifier     (default: io.github.junro.iconiq)
#   APP_PATH        path to the built .app    (default: build-sim/Build/Products/Debug-iphonesimulator/Iconiq.app)
#   SCREENSHOT_DIR  output folder             (default: screenshots)
set -u

SIMULATOR_NAME="${SIMULATOR_NAME:-iPhone 17}"
SIMULATOR_OS="${SIMULATOR_OS:-26.5}"
BUNDLE_ID="${BUNDLE_ID:-io.github.junro.iconiq}"
APP_PATH="${APP_PATH:-build-sim/Build/Products/Debug-iphonesimulator/Iconiq.app}"
SCREENSHOT_DIR="${SCREENSHOT_DIR:-screenshots}"

# One place that lists the demo screens. Keep in sync with DemoScreen in App/IconiqApp.swift.
DEMOS=(home empty download live paused speakers notes media settings largetext)

mkdir -p "$SCREENSHOT_DIR"

OS_DASHED="$(echo "$SIMULATOR_OS" | tr '.' '-')"
UDID="$(xcrun simctl list devices available -j | jq -r \
  --arg name "$SIMULATOR_NAME" --arg os "$OS_DASHED" '
  [.devices | to_entries[]
   | select(.key | test("iOS-" + $os + "$"))
   | .value[] | select(.name == $name and .isAvailable == true)][0].udid // empty')"

if [ -z "${UDID:-}" ]; then
  echo "error: simulator $SIMULATOR_NAME (iOS $SIMULATOR_OS) not found" >&2
  xcrun simctl list devices available >&2 || true
  exit 1
fi
echo "Using simulator $SIMULATOR_NAME (iOS $SIMULATOR_OS), UDID $UDID"

xcrun simctl boot "$UDID" || true
xcrun simctl bootstatus "$UDID" -b
xcrun simctl status_bar "$UDID" override \
  --time "9:41" --batteryState charged --batteryLevel 100 \
  --wifiBars 3 --cellularBars 4 --dataNetwork wifi || true
xcrun simctl ui "$UDID" appearance dark || true

xcrun simctl install "$UDID" "$APP_PATH"

failures=0
for demo in "${DEMOS[@]}"; do
  echo "Screenshot: --demo $demo"
  shot_ok=0
  for attempt in 1 2; do
    xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
    sleep 2
    if ! xcrun simctl launch "$UDID" "$BUNDLE_ID" --demo "$demo"; then
      echo "warning: launch failed for --demo $demo (attempt $attempt)" >&2
      continue
    fi
    sleep 7
    if xcrun simctl io "$UDID" screenshot --type=png "$SCREENSHOT_DIR/$demo.png"; then
      shot_ok=1
      break
    fi
    echo "warning: screenshot failed for --demo $demo (attempt $attempt)" >&2
  done
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
  if [ "$shot_ok" -ne 1 ]; then
    echo "error: no screenshot for --demo $demo" >&2
    failures=$((failures + 1))
  fi
done

# One lesson video made by the real app: equations need an app window, so tests cannot cover them.
echo "Media check: --media-check"
CONTAINER="$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)"
RESULT="$CONTAINER/Documents/media-check/result.txt"
rm -rf "$CONTAINER/Documents/media-check"
xcrun simctl launch "$UDID" "$BUNDLE_ID" --media-check || true
for _ in $(seq 1 120); do
  [ -f "$RESULT" ] && break
  sleep 5
done
mkdir -p "$SCREENSHOT_DIR/media-check"
for item in video.mp4 stills manifest.json result.txt; do
  cp -R "$CONTAINER/Documents/media-check/$item" "$SCREENSHOT_DIR/media-check/" || true
done
xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
if grep -q "^ok" "$RESULT" 2>/dev/null; then
  cat "$RESULT"; echo
else
  echo "error: media check did not pass: $(cat "$RESULT" 2>/dev/null || echo "no result after 10 minutes")" >&2
  failures=$((failures + 1))
fi

ls -lh "$SCREENSHOT_DIR"
if [ "$failures" -ne 0 ]; then
  echo "error: $failures screenshot(s) failed" >&2
  exit 1
fi
if [ -z "$(ls -A "$SCREENSHOT_DIR" 2>/dev/null)" ]; then
  echo "error: no screenshots produced" >&2
  exit 1
fi
