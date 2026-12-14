#!/usr/bin/env bash
# Builds release macOS app and copies to Desktop with version + timestamp in the name.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
VERSION_LINE=$(grep '^version:' pubspec.yaml | head -1 | sed 's/^version:[[:space:]]*//')
VERSION="${VERSION_LINE%%+*}"
STAMP=$(date +%y.%m.%d.%H.%M)
echo "Building MemoSquare $VERSION (stamp $STAMP)…"
flutter build macos --release
APP=$(find "${ROOT}/build/macos/Build/Products/Release" -maxdepth 1 -name "*.app" 2>/dev/null | head -1)
if [[ -z "${APP}" ]]; then
  echo "error: no .app under build/macos/Build/Products/Release"
  exit 1
fi
DESK="${HOME}/Desktop"
OUT="${DESK}/MemoSquare_${VERSION}_${STAMP}_fix.app"
rm -rf "${OUT}"
cp -R "${APP}" "${OUT}"
echo "Release copied to: ${OUT}"
