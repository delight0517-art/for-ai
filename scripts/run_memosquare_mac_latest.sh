#!/usr/bin/env bash
# Builds the latest macOS Release bundle from this repo and opens it (no flutter run — survives closing Terminal).
set -euo pipefail

ROOT="${MEMO_SQUARE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$ROOT"

LOG_DIR="${ROOT}/logs"
mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/mac_latest_build.log"

export PATH="${PATH}:/opt/homebrew/bin:/usr/local/bin:${HOME}/flutter/bin:${HOME}/development/flutter/bin:${HOME}/fvm/default/bin"

{
  echo "---- $(date '+%Y-%m-%d %H:%M:%S %z') ----"
  echo "ROOT=${ROOT}"
} >>"$LOG_FILE"

if ! command -v flutter >/dev/null 2>&1; then
  echo "error: flutter not found in PATH. Add Flutter to PATH or install via Homebrew." | tee -a "$LOG_FILE" >&2
  exit 127
fi

bash "${ROOT}/scripts/verify_canonical_product.sh" >>"$LOG_FILE" 2>&1

# One-time (or repair): brand PNG + macOS/iOS icon sets so Dock / Launchpad / Desktop launcher are not blank.
shopt -s nullglob
_mac_icons=(macos/Runner/Assets.xcassets/AppIcon.appiconset/*.png)
shopt -u nullglob
if [[ ! -f "${ROOT}/assets/icon/app_icon.png" ]] || [[ ${#_mac_icons[@]} -eq 0 ]]; then
  {
    echo "$(date '+%Y-%m-%d %H:%M:%S'): missing icon assets — generating…"
  } >>"$LOG_FILE"
  if command -v python3 >/dev/null 2>&1; then
    python3 "${ROOT}/scripts/generate_brand_icon.py" >>"$LOG_FILE" 2>&1 || true
  fi
  (cd "$ROOT" && flutter pub get >>"$LOG_FILE" 2>&1 && dart run flutter_launcher_icons >>"$LOG_FILE" 2>&1) || true
fi

# Step A: Flutter sets up ephemeral xcconfig + runs pod install without building.
echo "flutter build macos --config-only --release" >>"$LOG_FILE"
set +e
flutter build macos --config-only --release >>"$LOG_FILE" 2>&1
code=$?
set -e
if [[ "$code" -ne 0 ]]; then
  echo "error: flutter config-only failed (exit $code). See $LOG_FILE" >&2
  exit "$code"
fi

# Step B: xcodebuild does the real build with -allowProvisioningUpdates so
# Apple Developer Program profiles (incl. iCloud container) auto-provision.
WORKSPACE="macos/Runner.xcworkspace"
if [[ ! -d "$WORKSPACE" ]]; then
  echo "error: $WORKSPACE missing" | tee -a "$LOG_FILE" >&2
  exit 1
fi

echo "xcodebuild build -allowProvisioningUpdates" >>"$LOG_FILE"
set +e
xcodebuild \
  -workspace "$WORKSPACE" \
  -scheme Runner \
  -configuration Release \
  -derivedDataPath build/macos \
  -destination 'generic/platform=macOS' \
  -allowProvisioningUpdates \
  build >>"$LOG_FILE" 2>&1
code=$?
set -e
if [[ "$code" -ne 0 ]]; then
  # Detect the "Apple ID not signed in to Xcode" case and print a helpful note.
  if grep -qE "No Accounts|No profiles for '|provisioning profile|Add a new account" "$LOG_FILE"; then
    cat <<'NEEDS_XCODE_LOGIN' | tee -a "$LOG_FILE" >&2

╭─────────────────────────────────────────────────────────────────╮
│  Xcode needs your Apple Developer Apple ID — one-time setup.    │
├─────────────────────────────────────────────────────────────────┤
│  1) Open Xcode (we just opened it for you).                     │
│  2) Press Cmd+,    (or menu: Xcode → Settings…).                │
│  3) Click the "Accounts" tab at the top.                        │
│  4) Click the "+" at the bottom-left → choose "Apple ID".       │
│  5) Sign in with the Apple ID enrolled in Apple Developer       │
│     Program ($99/yr). Wait until your team name appears.        │
│  6) Quit Xcode (Cmd+Q).                                         │
│  7) Re-run this command:                                        │
│       bash scripts/run_memosquare_mac_latest.sh                 │
│                                                                 │
│  After step 5, every future build is fully headless — no Xcode  │
│  needed. This step is required by Apple, not by us.             │
╰─────────────────────────────────────────────────────────────────╯
NEEDS_XCODE_LOGIN
    open -a Xcode >/dev/null 2>&1 || true
  fi
  echo "error: xcodebuild macos failed (exit $code). See $LOG_FILE" >&2
  exit "$code"
fi

APP="${ROOT}/build/macos/Build/Products/Release/MemoSquare.app"
if [[ ! -d "$APP" ]]; then
  echo "error: built app not found at $APP" | tee -a "$LOG_FILE" >&2
  exit 1
fi

echo "Opening $APP" >>"$LOG_FILE"
open "$APP"
