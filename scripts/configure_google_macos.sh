#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
XCCONFIG_PATH="$ROOT_DIR/macos/Runner/Configs/AppInfo.xcconfig"

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 /path/to/GoogleService-Info.plist"
  exit 1
fi

PLIST_PATH="$1"
if [[ ! -f "$PLIST_PATH" ]]; then
  echo "File not found: $PLIST_PATH"
  exit 1
fi

if ! command -v /usr/libexec/PlistBuddy >/dev/null 2>&1; then
  echo "PlistBuddy not available on this machine."
  exit 1
fi

CLIENT_ID="$(/usr/libexec/PlistBuddy -c 'Print :CLIENT_ID' "$PLIST_PATH" 2>/dev/null || true)"
REVERSED_CLIENT_ID="$(/usr/libexec/PlistBuddy -c 'Print :REVERSED_CLIENT_ID' "$PLIST_PATH" 2>/dev/null || true)"
SERVER_CLIENT_ID="$(/usr/libexec/PlistBuddy -c 'Print :SERVER_CLIENT_ID' "$PLIST_PATH" 2>/dev/null || true)"

if [[ -z "${CLIENT_ID:-}" || -z "${REVERSED_CLIENT_ID:-}" ]]; then
  echo "Missing CLIENT_ID or REVERSED_CLIENT_ID in $PLIST_PATH"
  exit 1
fi

python3 - <<'PY' "$XCCONFIG_PATH" "$CLIENT_ID" "$SERVER_CLIENT_ID" "$REVERSED_CLIENT_ID"
import re
import sys

path, client_id, server_client_id, reversed_client_id = sys.argv[1:5]

with open(path, "r", encoding="utf-8") as f:
    content = f.read()

def set_key(src: str, key: str, value: str) -> str:
    pattern = re.compile(rf"^{re.escape(key)}\s*=.*$", re.MULTILINE)
    line = f"{key} = {value}"
    if pattern.search(src):
        return pattern.sub(line, src)
    return src.rstrip() + "\n" + line + "\n"

content = set_key(content, "GOOGLE_CLIENT_ID", client_id)
content = set_key(content, "GOOGLE_SERVER_CLIENT_ID", server_client_id)
content = set_key(content, "GOOGLE_REVERSED_CLIENT_ID", reversed_client_id)

with open(path, "w", encoding="utf-8") as f:
    f.write(content)
PY

echo "Updated $XCCONFIG_PATH"
echo "GOOGLE_CLIENT_ID = $CLIENT_ID"
echo "GOOGLE_SERVER_CLIENT_ID = ${SERVER_CLIENT_ID:-<empty>}"
echo "GOOGLE_REVERSED_CLIENT_ID = $REVERSED_CLIENT_ID"
