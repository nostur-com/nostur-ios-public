#!/usr/bin/env bash
# Build, install, and launch Nostur on the iOS Simulator (Xcode Play equivalent).
#
# Usage:
#   ./scripts/run-sim.sh
#   ./scripts/run-sim.sh "iPhone 18 Pro Max"
#   ./scripts/run-sim.sh "iPhone Duo"
#   DEVICE="iPhone Air" ./scripts/run-sim.sh
#   ./scripts/run-sim.sh --build-only  # build and install without launching
#   ./scripts/run-sim.sh --no-build   # reinstall/launch last build only
#   ./scripts/run-sim.sh --no-ui      # leave simulator windows and other devices alone
#
# By default uses Xcode’s normal DerivedData (same cache as Xcode / bare xcodebuild).
# Optional: DERIVED_DATA=/path/to/project-derived-data for an isolated build root.
# Do not set DERIVED_DATA to the parent …/Xcode/DerivedData folder — that is not
# the default layout and will not share Xcode’s Nostur-<hash> cache.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SCHEME="${SCHEME:-Nostur}"
BUNDLE_ID="${BUNDLE_ID:-nostur.com.Nostur}"
DEVICE="${DEVICE:-iPhone 18 Pro Max}"
DO_BUILD=1
DO_LAUNCH=1
OPEN_UI=1

# Optional isolated DerivedData. Empty = Xcode default (…/DerivedData/Nostur-<hash>/).
DERIVED_DATA="${DERIVED_DATA:-}"
DEFAULT_DD_PARENT="${HOME}/Library/Developer/Xcode/DerivedData"

# If someone exported the parent DerivedData folder (common .zshrc mistake), ignore it
# so we actually share the default per-project cache with Xcode / CLI builds.
if [[ -n "$DERIVED_DATA" ]]; then
  resolved_dd="$(cd "$DERIVED_DATA" 2>/dev/null && pwd)" || resolved_dd=""
  resolved_parent="$(cd "$DEFAULT_DD_PARENT" 2>/dev/null && pwd)" || resolved_parent=""
  if [[ -n "$resolved_dd" && -n "$resolved_parent" && "$resolved_dd" == "$resolved_parent" ]]; then
    echo "==> Note: DERIVED_DATA points at the Xcode parent folder; using default per-project DerivedData instead"
    DERIVED_DATA=""
  fi
fi

for arg in "$@"; do
  case "$arg" in
    --build-only)
      DO_LAUNCH=0
      ;;
    --no-build)
      DO_BUILD=0
      ;;
    --no-ui)
      OPEN_UI=0
      ;;
    --help|-h)
      cat <<'HELP'
Build, install, and launch Nostur on the iOS Simulator (Xcode Play equivalent).

Usage:
  ./scripts/run-sim.sh
  ./scripts/run-sim.sh "iPhone 18 Pro Max"
  ./scripts/run-sim.sh "iPhone Duo"
  DEVICE="iPhone Air" ./scripts/run-sim.sh
  ./scripts/run-sim.sh --build-only  # build and install without launching
  ./scripts/run-sim.sh --no-build   # reinstall/launch last build only
  ./scripts/run-sim.sh --no-ui      # do not open the UI or change other devices

Env:
  DEVELOPER_DIR Optional Xcode Developer directory; otherwise uses xcode-select.
  DEVICE        Exact simulator name or UDID (default: iPhone 18 Pro Max)
  SCHEME        Xcode scheme (default: Nostur)
  BUNDLE_ID     App id (default: nostur.com.Nostur)
  DERIVED_DATA  Optional isolated build root. Leave unset to use Xcode’s default
                DerivedData (shared with Xcode / bare xcodebuild). Do not set this
                to the parent …/Xcode/DerivedData folder.
HELP
      exit 0
      ;;
    *)
      DEVICE="$arg"
      ;;
  esac
done

echo "==> Device:      ${DEVICE}"
echo "==> Scheme:      ${SCHEME}"
if [[ -n "$DERIVED_DATA" ]]; then
  echo "==> DerivedData: ${DERIVED_DATA} (custom)"
else
  echo "==> DerivedData: default (Xcode …/DerivedData/Nostur-*/)"
fi
echo "==> Bundle ID:   ${BUNDLE_ID}"

# Runtime IDs can include device-specific suffixes (e.g. iOS-27-2-iPhone19-4).
selection="$(xcrun simctl list devices available --json | python3 -c '
import json, re, sys

target = sys.argv[1]
matches = []
for runtime, devices in json.load(sys.stdin)["devices"].items():
    version = re.search(r"\.iOS-(\d+(?:-\d+)*)", runtime)
    if not version:
        continue
    for device in devices:
        if target == device["name"] or target.upper() == device["udid"]:
            matches.append((tuple(map(int, version[1].split("-"))), device["state"] == "Booted", device["udid"]))
if not matches:
    sys.exit(f"No available iOS simulator matching {target!r}. Run xcrun simctl list devices available")
version, _, udid = max(matches)
print(udid, ".".join(map(str, version)))
' "$DEVICE")"
read -r UDID IOS_VERSION <<< "$selection"
echo "==> UDID:        ${UDID} (iOS ${IOS_VERSION})"

# Resolve the UI from the same Xcode that supplies simctl and xcodebuild.
# Xcode 27 moved the simulator UI to Contents/Applications/DeviceHub.app.
XCODE_DEVELOPER_DIR="$(xcode-select -p)"
if [[ -n "${DEVELOPER_DIR:-}" ]]; then
  XCODE_DEVELOPER_DIR="$DEVELOPER_DIR"
fi
# DEVELOPER_DIR also accepts an Xcode.app bundle path.
if [[ "$XCODE_DEVELOPER_DIR" == *.app ]]; then
  XCODE_DEVELOPER_DIR="$XCODE_DEVELOPER_DIR/Contents/Developer"
fi
DEVICE_HUB_APP="$XCODE_DEVELOPER_DIR/../Applications/DeviceHub.app"
SIMULATOR_APP="$XCODE_DEVELOPER_DIR/Applications/Simulator.app"
if [[ "$OPEN_UI" -eq 1 && ! -d "$DEVICE_HUB_APP" && ! -d "$SIMULATOR_APP" ]]; then
  echo "error: no Device Hub or Simulator app in selected Xcode: $XCODE_DEVELOPER_DIR"
  exit 1
fi

# Boot only our target first (before opening the simulator UI).
STATE="$(xcrun simctl list devices | grep "$UDID" | grep -oE '\((Shutdown|Booted|Booting)\)' | head -1 || true)"
if [[ "$STATE" != "(Booted)" ]]; then
  echo "==> Booting simulator..."
  xcrun simctl boot "$UDID" 2>/dev/null || true
  xcrun simctl bootstatus "$UDID" -b
fi

if [[ "$OPEN_UI" -eq 0 ]]; then
  echo "==> Leaving simulator UI and other devices unchanged"
elif [[ -d "$DEVICE_HUB_APP" ]]; then
  echo "==> Opening Device Hub: $DEVICE_HUB_APP"
  open -a "$DEVICE_HUB_APP"
  echo "==> Select $DEVICE in Device Hub to view its screen."
else
  # Legacy Xcode: shut down other booted simulators to avoid extra windows.
  # (open -a Simulator restores last-used devices; CurrentDeviceUDID may differ from our target.)
  while read -r other_udid; do
    [[ -z "$other_udid" || "$other_udid" == "$UDID" ]] && continue
    echo "==> Shutting down other simulator: $other_udid"
    xcrun simctl shutdown "$other_udid" 2>/dev/null || true
  done < <(xcrun simctl list devices | awk -F '[()]' '/\(Booted\)/ { print $2 }')

  # Point Simulator.app at our device so it doesn't reopen a different last-used one.
  defaults write com.apple.iphonesimulator CurrentDeviceUDID "$UDID"

  open -a "$SIMULATOR_APP"
fi

DESTINATION="platform=iOS Simulator,id=${UDID}"

XCODEBUILD_ARGS=(
  -scheme "$SCHEME"
  -destination "$DESTINATION"
  -quiet
)
if [[ -n "$DERIVED_DATA" ]]; then
  XCODEBUILD_ARGS+=(-derivedDataPath "$DERIVED_DATA")
fi

if [[ "$DO_BUILD" -eq 1 ]]; then
  echo "==> Building..."
  xcodebuild "${XCODEBUILD_ARGS[@]}" build
  echo "==> Build succeeded"
fi

# Only install the product for this workspace and destination.
APP_PATH="$(xcodebuild "${XCODEBUILD_ARGS[@]}" -showBuildSettings -json | python3 -c '
import json, os, sys
for target in json.load(sys.stdin):
    settings = target["buildSettings"]
    if settings.get("FULL_PRODUCT_NAME") == "Nostur.app":
        print(os.path.join(settings["TARGET_BUILD_DIR"], settings["FULL_PRODUCT_NAME"]))
        break
')"
if [[ -z "${APP_PATH:-}" || ! -d "$APP_PATH" ]]; then
  echo "error: could not find Nostur.app"
  echo "Run without --no-build first (or check DERIVED_DATA)."
  exit 1
fi

echo "==> Installing: $APP_PATH"
xcrun simctl install "$UDID" "$APP_PATH"

# Match BuildIdentity.swift using the product just installed.
binary="$APP_PATH/Nostur.debug.dylib"
[[ -f "$binary" ]] || binary="$APP_PATH/Nostur"
build_id="$(xcrun dwarfdump --uuid "$binary" | awk '/^UUID:/ && !id {id=tolower(substr($2,1,8))} END {print id}')" || build_id=""
echo "==> TEST_BUILD_ID: ${build_id:-unknown}"

if [[ "$DO_LAUNCH" -eq 1 ]]; then
  echo "==> Launching $BUNDLE_ID"
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
  xcrun simctl launch "$UDID" "$BUNDLE_ID"
  echo "==> Done"
else
  echo "==> Build-only complete (not launching)"
fi
