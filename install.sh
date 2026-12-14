#!/usr/bin/env bash
set -euo pipefail

DEFAULT_REPO_URL="https://github.com/delight0517-art/for-ai.git"
DEFAULT_BRANCH="main"

FOR_AI_HOME="${FOR_AI_HOME:-$HOME/.for-ai}"
BIN_DIR="${FOR_AI_BIN_DIR:-$HOME/.local/bin}"
REPO_URL="${FOR_AI_REPO_URL:-$DEFAULT_REPO_URL}"
BRANCH="${FOR_AI_BRANCH:-$DEFAULT_BRANCH}"
CLIENTS=""
REGISTER_MCP=1
ENABLE_AUTO_UPDATE=1
UPDATE_INTERVAL_HOURS=6
BUILD_APP=0
BUILD_RUST=1
SYNC_ONLY=0

usage() {
  cat <<'EOF'
FOR AI & FOR AI MCP Installer

Usage:
  bash install.sh [options]
  curl -fsSL https://raw.githubusercontent.com/delight0517-art/for-ai/main/install.sh | bash

Options:
  --prefix <dir>          Install home directory (default: ~/.for-ai)
  --bin-dir <dir>         CLI bin directory (default: ~/.local/bin)
  --repo-url <url>        Git repository URL (default: delight0517-art/for-ai)
  --branch <name>         Git branch to install/track (default: main)
  --clients <list>        Comma-separated MCP clients: antigravity,codex,claude-desktop,claude-code,cursor,gemini-cli,all
  --no-mcp                Skip automatic MCP client registration
  --no-auto-update        Do not enable background auto-update schedule
  --interval <hours>      Auto-update check interval in hours (default: 6)
  --with-app              Build and install ~/Applications/For AI.app on macOS (requires Flutter + Xcode)
  --no-rust               Skip building Rust core library (libfor_ai_core.dylib)
  --sync-only             Refresh CLI wrappers and skills only (used by updater)
  -h, --help              Show this help message
EOF
}

log() {
  printf '[for-ai-install] %s\n' "$*"
}

warn() {
  printf '[for-ai-install] warning: %s\n' "$*" >&2
}

fail() {
  printf '[for-ai-install] error: %s\n' "$*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --prefix)
      FOR_AI_HOME="${2:?missing value for --prefix}"
      shift 2
      ;;
    --bin-dir)
      BIN_DIR="${2:?missing value for --bin-dir}"
      shift 2
      ;;
    --repo-url)
      REPO_URL="${2:?missing value for --repo-url}"
      shift 2
      ;;
    --branch)
      BRANCH="${2:?missing value for --branch}"
      shift 2
      ;;
    --clients)
      CLIENTS="${2:?missing value for --clients}"
      shift 2
      ;;
    --no-mcp)
      REGISTER_MCP=0
      shift
      ;;
    --no-auto-update)
      ENABLE_AUTO_UPDATE=0
      shift
      ;;
    --interval)
      UPDATE_INTERVAL_HOURS="${2:?missing value for --interval}"
      shift 2
      ;;
    --with-app)
      BUILD_APP=1
      shift
      ;;
    --no-rust)
      BUILD_RUST=0
      shift
      ;;
    --sync-only)
      SYNC_ONLY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      fail "Unknown option: $1 (run with --help)"
      ;;
  esac
done

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"

command -v git >/dev/null 2>&1 || fail "git is required."
PYTHON_BIN="$(command -v python3 || true)"
[[ -n "$PYTHON_BIN" ]] || fail "python3 (>= 3.9) is required."

"$PYTHON_BIN" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 9) else 1)' \
  || fail "python3 3.9+ is required (found: $("$PYTHON_BIN" --version 2>&1))."

NODE_BIN="$(command -v node || true)"
if [[ -z "$NODE_BIN" ]]; then
  warn "node was not found; 'auto-for-ai' and 'for-ai-takeover' MCP servers will work, while 'for-ai' Node connector commands require Node.js 18+."
fi

# Resolve source repository directory:
# 1. FOR_AI_REPO_DIR if explicitly provided
# 2. Local checkout if install.sh is executed inside a cloned repo
# 3. Clone or fast-forward into $FOR_AI_HOME/repo
SCRIPT_SOURCE="${BASH_SOURCE[0]:-}"
SCRIPT_DIR=""
if [[ -n "$SCRIPT_SOURCE" && -f "$SCRIPT_SOURCE" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_SOURCE")" && pwd)"
fi

mkdir -p "$FOR_AI_HOME" "$FOR_AI_HOME/logs" "$BIN_DIR"

if [[ -n "${FOR_AI_REPO_DIR:-}" && -f "${FOR_AI_REPO_DIR}/tools/for-ai-bridge/auto_for_ai_mcp.py" ]]; then
  REPO_DIR="$(cd "$FOR_AI_REPO_DIR" && pwd)"
elif [[ -n "$SCRIPT_DIR" && -f "$SCRIPT_DIR/tools/for-ai-bridge/auto_for_ai_mcp.py" ]]; then
  REPO_DIR="$SCRIPT_DIR"
else
  REPO_DIR="$FOR_AI_HOME/repo"
  if [[ -d "$REPO_DIR/.git" ]]; then
    log "Updating existing repository at $REPO_DIR"
    if [[ -z "$(git -C "$REPO_DIR" status --porcelain)" ]]; then
      git -C "$REPO_DIR" fetch --quiet origin "$BRANCH"
      git -C "$REPO_DIR" merge --ff-only "origin/$BRANCH"
    else
      warn "Local changes present in $REPO_DIR; keeping current working tree."
    fi
  else
    log "Cloning $REPO_URL ($BRANCH) into $REPO_DIR"
    git clone --branch "$BRANCH" "$REPO_URL" "$REPO_DIR"
  fi
fi

export FOR_AI_HOME
export FOR_AI_REPO_DIR="$REPO_DIR"

if [[ "$BUILD_RUST" -eq 1 && "$(uname -s)" == "Darwin" ]] && command -v cargo >/dev/null 2>&1; then
  if [[ ! -f "$REPO_DIR/tools/for-ai-bridge/bin/libfor_ai_core.dylib" || "$SYNC_ONLY" -eq 0 ]]; then
    log "Building Rust native core (libfor_ai_core.dylib)..."
    if ! bash "$REPO_DIR/tools/for-ai-bridge/build_rust_core.sh"; then
      warn "Rust core build failed; Python fallback implementation remains active."
    fi
  fi
fi

install_wrapper() {
  local name="$1"
  local body="$2"
  local target="$BIN_DIR/$name"
  cat > "$target" <<EOF
#!/usr/bin/env bash
set -euo pipefail
$body
EOF
  chmod +x "$target"
}

log "Installing CLI commands into $BIN_DIR..."
install_wrapper "for-ai-mcp" "exec \"$PYTHON_BIN\" \"$REPO_DIR/tools/for-ai-bridge/auto_for_ai_mcp.py\" \"\$@\""
install_wrapper "for-ai-takeover-mcp" "exec \"$PYTHON_BIN\" \"$REPO_DIR/tools/for-ai-bridge/for_ai_takeover_mcp.py\" \"\$@\""
install_wrapper "for-ai-todo-done-local" "exec \"$PYTHON_BIN\" \"$REPO_DIR/tools/for-ai-connector/local_todo_write.py\" \"\$@\""
install_wrapper "for-ai-update" "exec env FOR_AI_HOME=\"$FOR_AI_HOME\" FOR_AI_REPO_DIR=\"$REPO_DIR\" \"$PYTHON_BIN\" \"$REPO_DIR/tools/for-ai-bridge/for_ai_updater.py\" \"\$@\""
install_wrapper "for-ai-uninstall" "exec bash \"$REPO_DIR/uninstall.sh\" --prefix \"$FOR_AI_HOME\" --bin-dir \"$BIN_DIR\" \"\$@\""

if [[ -n "$NODE_BIN" ]]; then
  install_wrapper "for-ai-connector" "exec \"$NODE_BIN\" \"$REPO_DIR/tools/for-ai-connector/bridge.cjs\" \"\$@\""
  install_wrapper "for-ai-call" "exec \"$NODE_BIN\" \"$REPO_DIR/tools/for-ai-connector/call-mcp.cjs\" \"\$@\""
  install_wrapper "for-ai-todos" "exec \"$NODE_BIN\" \"$REPO_DIR/tools/for-ai-connector/call-mcp.cjs\" for-ai-todos \"\$@\""
fi

# Install portable agent skills into detected client skill directories
sync_skills_dir() {
  local dest_root="$1"
  if [[ -d "$(dirname "$dest_root")" ]]; then
    mkdir -p "$dest_root/auto-for-ai" "$dest_root/for-ai-connect"
    cp "$REPO_DIR/skills/auto-for-ai/SKILL.md" "$dest_root/auto-for-ai/SKILL.md"
    cp "$REPO_DIR/tools/for-ai-connector/skills/for-ai-connect/SKILL.md" "$dest_root/for-ai-connect/SKILL.md"
  fi
}

sync_skills_dir "$HOME/.gemini/config/skills"
sync_skills_dir "$HOME/.codex/skills"

if [[ "$SYNC_ONLY" -eq 0 && "$REGISTER_MCP" -eq 1 ]]; then
  log "Registering FOR AI MCP servers with detected AI clients..."
  reg_args=(register --repo "$REPO_DIR" --python "$PYTHON_BIN")
  if [[ -n "$NODE_BIN" ]]; then
    reg_args+=(--node "$NODE_BIN")
  fi
  if [[ -n "$CLIENTS" ]]; then
    reg_args+=(--clients "$CLIENTS")
  fi
  "$PYTHON_BIN" "$REPO_DIR/tools/for-ai-bridge/for_ai_mcp_registry.py" "${reg_args[@]}"
fi

if [[ "$SYNC_ONLY" -eq 0 && "$ENABLE_AUTO_UPDATE" -eq 1 ]]; then
  log "Enabling background auto-update (every ${UPDATE_INTERVAL_HOURS}h)..."
  "$PYTHON_BIN" "$REPO_DIR/tools/for-ai-bridge/for_ai_updater.py" \
    --repo "$REPO_DIR" \
    --enable-auto \
    --interval "$UPDATE_INTERVAL_HOURS" >/dev/null
fi

APP_INSTALLED_PATH=""
if [[ "$SYNC_ONLY" -eq 0 && "$BUILD_APP" -eq 1 ]]; then
  [[ "$(uname -s)" == "Darwin" ]] || fail "--with-app currently supports macOS builds."
  command -v flutter >/dev/null 2>&1 || fail "Flutter SDK is required for --with-app."
  /usr/bin/xcrun --find xcodebuild >/dev/null 2>&1 || fail "Xcode is required for --with-app."
  log "Building For AI macOS application..."
  (
    cd "$REPO_DIR"
    flutter pub get
    flutter build macos --release -t lib/for_ai_mac_main.dart
  )
  BUILT_APP="$(find "$REPO_DIR/build/macos/Build/Products/Release" -maxdepth 1 -name '*.app' | head -1)"
  [[ -d "$BUILT_APP" ]] || fail "Built .app bundle not found in build/macos/Build/Products/Release"
  mkdir -p "$HOME/Applications"
  APP_INSTALLED_PATH="$HOME/Applications/For AI.app"
  rm -rf "$APP_INSTALLED_PATH"
  ditto "$BUILT_APP" "$APP_INSTALLED_PATH"
  log "Installed macOS app to $APP_INSTALLED_PATH"
fi

# Record installation manifest for clean uninstallation and status inspection
FOR_AI_MANIFEST_HOME="$FOR_AI_HOME" \
FOR_AI_MANIFEST_REPO="$REPO_DIR" \
FOR_AI_MANIFEST_BIN="$BIN_DIR" \
FOR_AI_MANIFEST_NODE="$NODE_BIN" \
FOR_AI_MANIFEST_AUTO="$ENABLE_AUTO_UPDATE" \
FOR_AI_MANIFEST_SYNC="$SYNC_ONLY" \
FOR_AI_MANIFEST_APP="$APP_INSTALLED_PATH" \
"$PYTHON_BIN" - <<'PY'
import json
import os
from datetime import datetime, timezone
from pathlib import Path

home = Path(os.environ["FOR_AI_MANIFEST_HOME"])
repo = Path(os.environ["FOR_AI_MANIFEST_REPO"])
bin_dir = Path(os.environ["FOR_AI_MANIFEST_BIN"])
node_bin = os.environ.get("FOR_AI_MANIFEST_NODE", "")
enable_auto = os.environ.get("FOR_AI_MANIFEST_AUTO") == "1"
sync_only = os.environ.get("FOR_AI_MANIFEST_SYNC") == "1"
app_path = os.environ.get("FOR_AI_MANIFEST_APP", "")

version_file = repo / "VERSION"
version = version_file.read_text(encoding="utf-8").strip() if version_file.exists() else "0.0.0"

wrappers = [
    "for-ai-mcp",
    "for-ai-takeover-mcp",
    "for-ai-todo-done-local",
    "for-ai-update",
    "for-ai-uninstall",
]
if node_bin:
    wrappers.extend(["for-ai-connector", "for-ai-call", "for-ai-todos"])

manifest_path = home / "install-manifest.json"
existing = {}
if manifest_path.exists():
    try:
        existing = json.loads(manifest_path.read_text(encoding="utf-8"))
    except Exception:
        existing = {}

manifest = {
    "version": version,
    "forAiHome": str(home),
    "repoDir": str(repo),
    "binDir": str(bin_dir),
    "wrappers": [str(bin_dir / w) for w in wrappers],
    "autoUpdateEnabled": bool(existing.get("autoUpdateEnabled", True)) if sync_only else enable_auto,
    "installedAppPath": app_path or existing.get("installedAppPath") or None,
    "updatedAt": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
}
manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
PY

if [[ "$SYNC_ONLY" -eq 0 ]]; then
  VERSION_STR="$(cat "$REPO_DIR/VERSION" 2>/dev/null || echo 'dev')"
  cat <<EOF

✓ FOR AI & FOR AI MCP ($VERSION_STR) installed!
  Repository : $REPO_DIR
  CLI Bin    : $BIN_DIR
  MCP Servers: for-ai, auto-for-ai, for-ai-takeover

Next steps:
  1. Ensure "$BIN_DIR" is in your PATH:
       export PATH="$BIN_DIR:\$PATH"
  2. Check update status anytime:
       for-ai-update --status
       for-ai-update --check
  3. Restart your AI client (Antigravity / Codex / Claude / Cursor) to load the MCP servers.
EOF
fi
