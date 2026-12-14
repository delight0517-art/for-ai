#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PYTHON_BIN="$(command -v python3 || true)"
if [[ -z "$PYTHON_BIN" ]]; then
  echo "python3 is required to run for-ai update." >&2
  exit 1
fi

exec "$PYTHON_BIN" "$SCRIPT_DIR/tools/for-ai-bridge/for_ai_updater.py" --repo "$SCRIPT_DIR" "$@"
