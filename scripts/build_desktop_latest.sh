#!/usr/bin/env bash
# Builds Release, opens MemoSquare, and keeps a timestamped copy on the Desktop (optional archive).
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCHIVE_DIR="${PROJECT_DIR}/releases"
mkdir -p "$ARCHIVE_DIR"

STAMP="$(date +'%Y-%m-%d_%H%M')"
VERSIONED_NAME="MemoSquare Mac version ${STAMP}.app"
VERSIONED_PATH="${ARCHIVE_DIR}/${VERSIONED_NAME}"

export MEMO_SQUARE_ROOT="$PROJECT_DIR"
"${PROJECT_DIR}/scripts/run_memosquare_mac_latest.sh"

SRC_APP="${PROJECT_DIR}/build/macos/Build/Products/Release/MemoSquare.app"
if [[ ! -d "$SRC_APP" ]]; then
  echo "Build output not found: $SRC_APP"
  exit 1
fi

rm -rf "$VERSIONED_PATH"
cp -R "$SRC_APP" "$VERSIONED_PATH"

echo "Archived copy (stays inside project, not on Desktop): $VERSIONED_PATH"
echo "Tip: run scripts/install_memosquare_mac_desktop_launcher.sh for a one-click Desktop launcher (no Terminal window)."
