#!/usr/bin/env bash
# Build + deploy MemoSquare to every device this host can reach.
# - macOS host: refreshes the Mac app, the physical iPhone app, the Android APK
#   (when present), and rewrites the Mac/iPhone Desktop launchers with today's
#   timestamp.
# - Logs go under logs/, never on the Desktop.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

STAMP="$(date +%Y%m%d_%H%M)"
HUMAN_STAMP="$(date +%Y-%m-%d_%H%M)"
LOG_DIR="$ROOT/logs"
mkdir -p "$LOG_DIR"
SUMMARY_LOG="$LOG_DIR/deploy_all_$STAMP.log"

echo "=== MemoSquare deploy_all_devices @ $HUMAN_STAMP ===" | tee "$SUMMARY_LOG"

HOST_OS="$(uname -s)"
echo "Host OS: $HOST_OS" | tee -a "$SUMMARY_LOG"

DEVICES_OUT="$LOG_DIR/flutter_devices_$STAMP.txt"
flutter devices >"$DEVICES_OUT" 2>&1 || true
cat "$DEVICES_OUT" | tee -a "$SUMMARY_LOG"

deploy_macos() {
  echo "--- macOS: build + launch ---" | tee -a "$SUMMARY_LOG"
  bash "$ROOT/scripts/run_memosquare_mac_latest.sh" >>"$SUMMARY_LOG" 2>&1 || \
    echo "macOS run script reported errors; see $SUMMARY_LOG" | tee -a "$SUMMARY_LOG"
  bash "$ROOT/scripts/install_memosquare_mac_desktop_launcher.sh" >>"$SUMMARY_LOG" 2>&1 || true
}

deploy_iphone() {
  local UDID
  UDID="$(awk -F'•' '/ios/ && !/simulator/ {gsub(/ /, "", $2); print $2; exit}' "$DEVICES_OUT")"
  if [[ -z "$UDID" ]]; then
    echo "No physical iPhone found — skipping iPhone deploy." | tee -a "$SUMMARY_LOG"
    return 0
  fi
  echo "--- iPhone: uninstall + reinstall on $UDID ---" | tee -a "$SUMMARY_LOG"
  flutter install -d "$UDID" --uninstall-only >>"$SUMMARY_LOG" 2>&1 || true
  flutter run -d "$UDID" --release --no-pub \
    --pid-file "$LOG_DIR/ios_release_$STAMP.pid" \
    >>"$LOG_DIR/ios_physical_install_$STAMP.log" 2>&1 &
  IOS_PID=$!
  # Wait for the install/launch step, then detach so the app keeps running on device.
  sleep 90
  if kill -0 "$IOS_PID" 2>/dev/null; then
    kill "$IOS_PID" 2>/dev/null || true
  fi
  echo "iPhone log: $LOG_DIR/ios_physical_install_$STAMP.log" | tee -a "$SUMMARY_LOG"
  bash "$ROOT/scripts/install_memosquare_iphone_desktop_launcher.sh" >>"$SUMMARY_LOG" 2>&1 || true
}

deploy_android() {
  local ANDROID_ID
  ANDROID_ID="$(awk -F'•' '/android-/ {gsub(/ /, "", $2); print $2; exit}' "$DEVICES_OUT")"
  if [[ -z "$ANDROID_ID" ]]; then
    echo "No Android device/emulator found — skipping Android deploy." | tee -a "$SUMMARY_LOG"
    return 0
  fi
  echo "--- Android: build + install + launch on $ANDROID_ID ---" | tee -a "$SUMMARY_LOG"
  flutter build apk --release >>"$SUMMARY_LOG" 2>&1 || {
    echo "Android build failed; see $SUMMARY_LOG" | tee -a "$SUMMARY_LOG"
    return 0
  }
  flutter install -d "$ANDROID_ID" >>"$SUMMARY_LOG" 2>&1 || true
  flutter run -d "$ANDROID_ID" --release --no-pub \
    >>"$LOG_DIR/android_install_$STAMP.log" 2>&1 &
  ANDROID_PID=$!
  sleep 45
  if kill -0 "$ANDROID_PID" 2>/dev/null; then
    kill "$ANDROID_PID" 2>/dev/null || true
  fi
}

if [[ "$HOST_OS" == "Darwin" ]]; then
  deploy_macos
  deploy_iphone
  deploy_android
elif [[ "$HOST_OS" == "Linux" ]]; then
  deploy_android
else
  echo "Unsupported host: $HOST_OS" | tee -a "$SUMMARY_LOG"
fi

echo "=== Done @ $(date +%Y-%m-%d_%H%M) ===" | tee -a "$SUMMARY_LOG"
echo "Summary log: $SUMMARY_LOG"
