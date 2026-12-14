#!/usr/bin/env bash
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST_DIR="${1:-/tmp/for-ai-opensource}"

mkdir -p "$DEST_DIR"

rsync -a --delete --delete-excluded \
  --exclude ".git" \
  --exclude ".DS_Store" \
  --exclude ".cursor" \
  --exclude ".cursor_trace" \
  --exclude ".dart_tool" \
  --exclude ".flutter-plugins" \
  --exclude ".flutter-plugins-dependencies" \
  --exclude "build" \
  --exclude "build-safe66" \
  --exclude "releases" \
  --exclude "TODO.md" \
  --exclude "logs" \
  --exclude "runtime-evidence" \
  --exclude "Archives" \
  --exclude "work" \
  --exclude "Pods" \
  --exclude "ephemeral" \
  --exclude "ios/Flutter/Generated.xcconfig" \
  --exclude "ios/Flutter/flutter_export_environment.sh" \
  --exclude "macos/Flutter/Generated.xcconfig" \
  --exclude "android/local.properties" \
  --exclude "android/.gradle" \
  --exclude "crates/*/target" \
  --exclude "**/__pycache__" \
  --exclude "*.pyc" \
  --exclude "*.dylib" \
  --exclude "*.so" \
  --exclude "tools/for-ai-bridge/bin/for_ai_auto_doctor" \
  --exclude "tools/for-ai-bridge/bin/for_ai_impl_promoter" \
  --exclude "scripts/deploy_to_rogan_iphone.sh" \
  --exclude "scripts/sync_windows_edition.sh" \
  --exclude "ios/Runner.xcodeproj/project.pbxproj.deletefix*" \
  "$SRC_DIR/" "$DEST_DIR/"

cat > "$DEST_DIR/.gitignore" <<'EOF'
# Flutter / Dart / Rust
.dart_tool/
.flutter-plugins
.flutter-plugins-dependencies
build/
build-safe66/
releases/*.app
**/Pods/
**/ephemeral/
ios/Flutter/Generated.xcconfig
ios/Flutter/flutter_export_environment.sh
macos/Flutter/Generated.xcconfig
android/local.properties
android/.gradle/
crates/*/target/
Cargo.lock

# Python / Node / OS
**/__pycache__/
*.pyc
.DS_Store

# Native binaries built locally by install.sh / build_rust_core.sh
tools/for-ai-bridge/bin/*.dylib
tools/for-ai-bridge/*.so

# Local logs & IDE state
logs/*.log
.cursor/
.cursor_trace/
EOF

echo "Running PII & secret audit on $DEST_DIR..."
AUDIT_HITS="$(cd "$DEST_DIR" && rg -n \
  --glob '!scripts/export_opensource.sh' \
  -e '/Users/rogan' \
  -e 'rogan2534' \
  -e 'cu_725f665b38ac2977d1' \
  -e 'ghp_[A-Za-z0-9]{20,}' \
  -e 'gho_[A-Za-z0-9]{20,}' \
  -e 'AIza[0-9A-Za-z_-]{20,}' \
  -e 'GOCSPX-[0-9A-Za-z_-]{10,}' \
  -e 'BEGIN [A-Z ]*PRIVATE KEY' \
  . || true)"

if [[ -n "$AUDIT_HITS" ]]; then
  echo "AUDIT FAILED — sensitive patterns found:" >&2
  printf '%s\n' "$AUDIT_HITS" >&2
  exit 1
fi

echo "✓ Exported and audited clean open-source tree at $DEST_DIR"
