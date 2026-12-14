#!/usr/bin/env bash
# Installs a double-clickable Desktop app that rebuilds from THIS repo and opens MemoSquare (no Terminal window).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DESK="${HOME}/Desktop"
STAMP="$(date +%Y-%m-%d_%H%M)"
SUPPORT="${HOME}/Library/Application Support/MemoSquare"
LAUNCHER_NAME="MemoSquare Mac version ${STAMP}.app"
LAUNCHER="${DESK}/${LAUNCHER_NAME}"

mkdir -p "$SUPPORT"

cat >"${SUPPORT}/run_latest.sh" <<EOF
#!/usr/bin/env bash
export MEMO_SQUARE_ROOT='${ROOT}'
exec '${ROOT}/scripts/run_memosquare_mac_latest.sh'
EOF
chmod +x "${SUPPORT}/run_latest.sh"

# Remove older launchers we created (avoid many indistinguishable icons on the Desktop).
find "$DESK" -maxdepth 1 \( -name 'MemoSquare Mac version *.app' -o -name 'MemoSquare Mac Latest *.app' \) -exec rm -rf {} + 2>/dev/null || true

AS_FILE="/tmp/memosquare_launcher_$$.applescript"
cleanup() { rm -f "$AS_FILE"; }
trap cleanup EXIT

cat >"$AS_FILE" <<'APPLESCRIPT'
on run
  set homePath to POSIX path of (path to home folder from user domain)
  set sh to homePath & "Library/Application Support/MemoSquare/run_latest.sh"
  with timeout of 7200 seconds
    do shell script "/bin/bash " & quoted form of sh
  end timeout
end run
APPLESCRIPT

osacompile -o "$LAUNCHER" "$AS_FILE"

# Prefer the real app icon on the launcher (distinct in Dock / Launchpad).
if [[ -f "${ROOT}/build/macos/Build/Products/Release/MemoSquare.app/Contents/Resources/AppIcon.icns" ]]; then
  cp "${ROOT}/build/macos/Build/Products/Release/MemoSquare.app/Contents/Resources/AppIcon.icns" \
    "${LAUNCHER}/Contents/Resources/applet.icns" || true
elif command -v flutter >/dev/null 2>&1; then
  (cd "$ROOT" && flutter build macos --release >/dev/null 2>&1) || true
  if [[ -f "${ROOT}/build/macos/Build/Products/Release/MemoSquare.app/Contents/Resources/AppIcon.icns" ]]; then
    cp "${ROOT}/build/macos/Build/Products/Release/MemoSquare.app/Contents/Resources/AppIcon.icns" \
      "${LAUNCHER}/Contents/Resources/applet.icns" || true
  fi
fi

echo "Installed launcher: $LAUNCHER"
echo "Double-click it anytime — it always rebuilds from: $ROOT"
echo "Build log (project only, not on Desktop): ${ROOT}/logs/mac_latest_build.log"
echo ""
echo "iPhone: connect with USB or same Wi‑Fi (trusted dev), then run:"
echo "  ${ROOT}/scripts/ios_install_latest.sh"
echo "  (or: flutter install from this repo after flutter build ios)"
echo ""
echo "Note: iCloud file sync is enabled on iOS; macOS needs iCloud capability + signing in Xcode to use the same container from the Mac app."
