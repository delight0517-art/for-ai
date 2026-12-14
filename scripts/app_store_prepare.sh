#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APPINFO="$PROJECT_DIR/macos/Runner/Configs/AppInfo.xcconfig"

if [[ ! -f "$APPINFO" ]]; then
  echo "Missing AppInfo.xcconfig"
  exit 1
fi

BUNDLE_ID="$(awk -F'=' '/^PRODUCT_BUNDLE_IDENTIFIER/{gsub(/ /,"",$2); print $2}' "$APPINFO")"
PRODUCT_NAME="$(awk -F'=' '/^PRODUCT_NAME/{gsub(/ /,"",$2); print $2}' "$APPINFO")"

if [[ -z "${PRODUCT_NAME:-}" ]]; then
  echo "PRODUCT_NAME is empty in $APPINFO"
  exit 1
fi

if [[ -z "${BUNDLE_ID:-}" || "$BUNDLE_ID" == "com.example.appDeleteAssistant" ]]; then
  echo "Set a real PRODUCT_BUNDLE_IDENTIFIER in $APPINFO before App Store upload."
  echo "Current: ${BUNDLE_ID:-<empty>}"
  exit 1
fi

echo "Preparing App Store release build..."
cd "$PROJECT_DIR"
flutter clean
flutter pub get
flutter analyze
flutter test
flutter build macos --release

APP_PATH="$PROJECT_DIR/build/macos/Build/Products/Release/${PRODUCT_NAME}.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "Release app not found: $APP_PATH"
  exit 1
fi

echo ""
echo "Release app is ready:"
echo "  $APP_PATH"
echo ""
echo "Next in Xcode Organizer:"
echo "  1) Open macos/Runner.xcworkspace"
echo "  2) Select Any Mac (Apple Silicon)"
echo "  3) Product -> Archive"
echo "  4) Distribute App -> App Store Connect -> Upload"
