#!/usr/bin/env bash
# Build the latest iOS app from THIS repo and install it on a connected / trusted device (flutter install).
# Logs only under the project: logs/ios_install_latest.log
# Requires: Xcode + signing set up for Runner, device unlocked, developer mode on iPhone if prompted.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

export PATH="${PATH}:/opt/homebrew/bin:/usr/local/bin:${HOME}/flutter/bin:${HOME}/development/flutter/bin:${HOME}/fvm/default/bin"

LOG_DIR="${ROOT}/logs"
mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/ios_install_latest.log"

{
  echo "---- $(date '+%Y-%m-%d %H:%M:%S %z') ----"
  echo "ROOT=${ROOT}"
} >>"$LOG_FILE"

if ! command -v flutter >/dev/null 2>&1; then
  echo "error: flutter not found in PATH." | tee -a "$LOG_FILE" >&2
  exit 127
fi

DEVICE_ID="${1:-}"
if [[ -z "$DEVICE_ID" ]]; then
  DEVICE_ID="$(flutter devices --machine 2>>"$LOG_FILE" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(next((x["id"] for x in d if x.get("targetPlatform") == "ios"), ""))' 2>>"$LOG_FILE" || true)"
fi
if [[ -z "$DEVICE_ID" ]]; then
  echo "error: no iPhone/iPad device found. Connect and trust the device, then rerun this script." | tee -a "$LOG_FILE" >&2
  exit 1
fi
echo "DEVICE_ID=${DEVICE_ID}" >>"$LOG_FILE"

# Repair blank icons (same rule as macOS launcher).
shopt -s nullglob
_ios_icons=(ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-*.png)
shopt -u nullglob
if [[ ! -f "${ROOT}/assets/icon/app_icon.png" ]] || [[ ${#_ios_icons[@]} -eq 0 ]]; then
  echo "$(date '+%Y-%m-%d %H:%M:%S'): generating icon assets…" >>"$LOG_FILE"
  if command -v python3 >/dev/null 2>&1; then
    python3 "${ROOT}/scripts/generate_brand_icon.py" >>"$LOG_FILE" 2>&1 || true
  fi
  (cd "$ROOT" && flutter pub get >>"$LOG_FILE" 2>&1 && dart run flutter_launcher_icons >>"$LOG_FILE" 2>&1) || true
fi

bash "${ROOT}/scripts/verify_canonical_product.sh" >>"$LOG_FILE" 2>&1

flutter pub get >>"$LOG_FILE" 2>&1
if ! flutter build ios >>"$LOG_FILE" 2>&1; then
  echo "error: flutter build ios failed. See $LOG_FILE" | tee -a "$LOG_FILE" >&2
  exit 1
fi

if ! flutter install -d "$DEVICE_ID" >>"$LOG_FILE" 2>&1; then
  echo "error: flutter install failed. See $LOG_FILE" >&2
  echo "Tip: unlock the iPhone, accept the trust dialog, and open ios/Runner.xcworkspace in Xcode to fix signing." >&2
  exit 1
fi

BUNDLE_ID="$(python3 - <<'PY'
import pathlib, re
pbx = pathlib.Path("ios/Runner.xcodeproj/project.pbxproj").read_text()
matches = re.findall(r"PRODUCT_BUNDLE_IDENTIFIER = ([^;]+);", pbx)
print(next((m.strip().strip('"') for m in matches if not m.endswith(".RunnerTests")), ""))
PY
)"
if [[ -n "$BUNDLE_ID" ]] && command -v xcrun >/dev/null 2>&1; then
  xcrun devicectl device process launch --device "$DEVICE_ID" "$BUNDLE_ID" >>"$LOG_FILE" 2>&1 || true
fi

echo "Installed latest build from this repo onto device ${DEVICE_ID}. Log: $LOG_FILE"
