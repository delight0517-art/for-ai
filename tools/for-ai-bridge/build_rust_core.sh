#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "For AI Rust core dylib builds require macOS." >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
CARGO_BIN="${CARGO_BIN:-$(command -v cargo || true)}"
if [[ -z "$CARGO_BIN" ]]; then
  for candidate in "$HOME/.cargo/bin/cargo" /opt/homebrew/bin/cargo /usr/local/bin/cargo; do
    if [[ -x "$candidate" ]]; then
      CARGO_BIN="$candidate"
      break
    fi
  done
fi
if [[ -z "$CARGO_BIN" || ! -x "$CARGO_BIN" ]]; then
  echo "cargo was not found; install Rust or set CARGO_BIN." >&2
  exit 2
fi

MANIFEST="$REPO_ROOT/crates/for_ai_core/Cargo.toml"
TARGET_DIR="$REPO_ROOT/crates/for_ai_core/target"
BUILT_LIB="$TARGET_DIR/release/libfor_ai_core.dylib"
TRACKED_LIB="$SCRIPT_DIR/bin/libfor_ai_core.dylib"

"$CARGO_BIN" build --manifest-path "$MANIFEST" --release --target-dir "$TARGET_DIR"
if [[ ! -f "$BUILT_LIB" ]]; then
  echo "cargo did not produce $BUILT_LIB" >&2
  exit 1
fi
if ! cmp -s "$BUILT_LIB" "$TRACKED_LIB"; then
  cp "$BUILT_LIB" "$TRACKED_LIB"
fi
ARCH_NAME="$(uname -m)"
printf 'Built %s (arch=%s)\n' "$TRACKED_LIB" "$ARCH_NAME"
