#!/usr/bin/env bash
# Installs a double-clickable Desktop app that builds, installs, and launches the latest iPhone build.
# No Terminal window is shown; logs stay inside this project under logs/ios_install_latest.log.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DESK="${HOME}/Desktop"
STAMP="$(date +%Y-%m-%d_%H%M)"
SUPPORT="${HOME}/Library/Application Support/MemoSquare"
LAUNCHER_NAME="MemoSquare iPhone version ${STAMP}.app"
LAUNCHER="${DESK}/${LAUNCHER_NAME}"

mkdir -p "$SUPPORT"

cat >"${SUPPORT}/install_latest_iphone.sh" <<EOF
#!/usr/bin/env bash
export MEMO_SQUARE_ROOT='${ROOT}'
exec '${ROOT}/scripts/ios_install_latest.sh'
EOF
chmod +x "${SUPPORT}/install_latest_iphone.sh"

# Remove older iPhone launchers created by this project so the Desktop keeps one obvious target.
find "$DESK" -maxdepth 1 \( -name 'MemoSquare iPhone version *.app' -o -name 'MemoSquare iPhone Latest *.app' \) -exec rm -rf {} + 2>/dev/null || true

AS_FILE="/tmp/memosquare_iphone_launcher_$$.applescript"
cleanup() { rm -f "$AS_FILE"; }
trap cleanup EXIT

cat >"$AS_FILE" <<'APPLESCRIPT'
on run
  set homePath to POSIX path of (path to home folder from user domain)
  set sh to homePath & "Library/Application Support/MemoSquare/install_latest_iphone.sh"
  with timeout of 7200 seconds
    do shell script "/bin/bash " & quoted form of sh
  end timeout
end run
APPLESCRIPT

osacompile -o "$LAUNCHER" "$AS_FILE"

# Use the app icon when available so the launcher is visually recognizable.
if [[ -f "${ROOT}/build/macos/Build/Products/Release/MemoSquare.app/Contents/Resources/AppIcon.icns" ]]; then
  cp "${ROOT}/build/macos/Build/Products/Release/MemoSquare.app/Contents/Resources/AppIcon.icns" \
    "${LAUNCHER}/Contents/Resources/applet.icns" || true
elif [[ -f "${ROOT}/assets/icon/app_icon.png" ]] && command -v sips >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
  ICONSET="/tmp/memosquare_iphone_launcher_$$.iconset"
  mkdir -p "$ICONSET"
  sips -z 16 16 "${ROOT}/assets/icon/app_icon.png" --out "$ICONSET/icon_16x16.png" >/dev/null
  sips -z 32 32 "${ROOT}/assets/icon/app_icon.png" --out "$ICONSET/icon_16x16@2x.png" >/dev/null
  sips -z 32 32 "${ROOT}/assets/icon/app_icon.png" --out "$ICONSET/icon_32x32.png" >/dev/null
  sips -z 64 64 "${ROOT}/assets/icon/app_icon.png" --out "$ICONSET/icon_32x32@2x.png" >/dev/null
  sips -z 128 128 "${ROOT}/assets/icon/app_icon.png" --out "$ICONSET/icon_128x128.png" >/dev/null
  sips -z 256 256 "${ROOT}/assets/icon/app_icon.png" --out "$ICONSET/icon_128x128@2x.png" >/dev/null
  sips -z 256 256 "${ROOT}/assets/icon/app_icon.png" --out "$ICONSET/icon_256x256.png" >/dev/null
  sips -z 512 512 "${ROOT}/assets/icon/app_icon.png" --out "$ICONSET/icon_256x256@2x.png" >/dev/null
  sips -z 512 512 "${ROOT}/assets/icon/app_icon.png" --out "$ICONSET/icon_512x512.png" >/dev/null
  cp "${ROOT}/assets/icon/app_icon.png" "$ICONSET/icon_512x512@2x.png"
  iconutil -c icns "$ICONSET" -o "${LAUNCHER}/Contents/Resources/applet.icns" || true
  rm -rf "$ICONSET"
fi

echo "Installed iPhone launcher: $LAUNCHER"
echo "Double-click it anytime — it installs the latest iPhone build from: $ROOT"
echo "Install log (project only, not on Desktop): ${ROOT}/logs/ios_install_latest.log"
