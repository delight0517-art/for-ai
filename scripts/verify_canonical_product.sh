#!/usr/bin/env bash
# Ensures this repo still matches the single canonical MemoSquare product line.
# Run before ios_install / mac build (called from those scripts).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

FAIL=0
warn() { echo "verify_canonical: WARN: $*" >&2; }
err() { echo "verify_canonical: ERROR: $*" >&2; FAIL=1; }

EXPECTED_IOS_BUNDLE="com.rogan.memosquare.dfbeta12"
EXPECTED_MAC_BUNDLE="com.rogan.memosquare"
EXPECTED_IOS_DISPLAY="MemoSky"
EXPECTED_REPO_FOLDER="22appmemosquare"

# 1) Must be the canonical repo folder name.
BASENAME="$(basename "$ROOT")"
if [[ "$BASENAME" != "$EXPECTED_REPO_FOLDER" ]]; then
  err "wrong repo folder: '$BASENAME' (expected '$EXPECTED_REPO_FOLDER')."
  err "Build only from: .../note_app_memo/$EXPECTED_REPO_FOLDER"
fi

# 2) iOS bundle ID in Xcode project.
IOS_PBX="ios/Runner.xcodeproj/project.pbxproj"
if [[ ! -f "$IOS_PBX" ]]; then
  err "missing $IOS_PBX"
else
  IOS_COUNT="$(grep -c "PRODUCT_BUNDLE_IDENTIFIER = ${EXPECTED_IOS_BUNDLE};" "$IOS_PBX" 2>/dev/null || true)"
  if [[ "${IOS_COUNT:-0}" -lt 2 ]]; then
    err "iOS PRODUCT_BUNDLE_IDENTIFIER must be $EXPECTED_IOS_BUNDLE (found ${IOS_COUNT:-0} Runner entries)."
  fi
  if grep -q "PRODUCT_BUNDLE_IDENTIFIER = ${EXPECTED_MAC_BUNDLE};" "$IOS_PBX" 2>/dev/null; then
    err "iOS project must NOT use production bundle $EXPECTED_MAC_BUNDLE (data container split)."
  fi
fi

# 3) macOS bundle ID.
MAC_XCCONFIG="macos/Runner/Configs/AppInfo.xcconfig"
if [[ -f "$MAC_XCCONFIG" ]]; then
  if ! grep -q "PRODUCT_BUNDLE_IDENTIFIER = ${EXPECTED_MAC_BUNDLE}" "$MAC_XCCONFIG"; then
    err "macOS AppInfo.xcconfig must set PRODUCT_BUNDLE_IDENTIFIER = $EXPECTED_MAC_BUNDLE"
  fi
else
  warn "missing $MAC_XCCONFIG"
fi

# 4) iOS display name.
IOS_PLIST="ios/Runner/Info.plist"
if [[ -f "$IOS_PLIST" ]]; then
  if ! grep -A1 'CFBundleDisplayName' "$IOS_PLIST" | grep -q "<string>${EXPECTED_IOS_DISPLAY}</string>"; then
    warn "ios/Runner/Info.plist CFBundleDisplayName may not be $EXPECTED_IOS_DISPLAY"
  fi
fi

# 5) Sticky-board UI marker still present (screenshot product line).
if ! grep -q 'useStickyNoteStyle' lib/main.dart 2>/dev/null; then
  err "lib/main.dart missing sticky-board UI (useStickyNoteStyle) — wrong product branch?"
fi
if ! grep -q 'Double-click to open the memo window' lib/main.dart 2>/dev/null; then
  warn "sticky-board hint text missing from lib/main.dart"
fi

# 6) Dart constants stay aligned (grep, no flutter needed).
DART_CFG="lib/config/canonical_product_identity.dart"
if [[ -f "$DART_CFG" ]]; then
  for token in "$EXPECTED_IOS_BUNDLE" "$EXPECTED_MAC_BUNDLE" "$EXPECTED_IOS_DISPLAY" "$EXPECTED_REPO_FOLDER"; do
    if ! grep -q "$token" "$DART_CFG"; then
      err "$DART_CFG missing token: $token"
    fi
  done
fi

# 7) Cwd must not be a forbidden sibling repo.
PARENT="$(dirname "$ROOT")"
for forbidden in 18Note; do
  if [[ "$(basename "$PWD")" == "$forbidden" ]]; then
    err "current directory is forbidden repo '$forbidden'. cd to $EXPECTED_REPO_FOLDER."
  fi
done

if [[ "$FAIL" -ne 0 ]]; then
  echo "verify_canonical: FAILED — fix identity before building. See Archives/Dev_Logs/CANONICAL_PRODUCT.md" >&2
  exit 1
fi

echo "verify_canonical: OK — $EXPECTED_REPO_FOLDER · iOS $EXPECTED_IOS_BUNDLE ($EXPECTED_IOS_DISPLAY) · macOS $EXPECTED_MAC_BUNDLE"
