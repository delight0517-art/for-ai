#!/usr/bin/env bash
set -euo pipefail

FOR_AI_HOME="${FOR_AI_HOME:-$HOME/.for-ai}"
BIN_DIR="${FOR_AI_BIN_DIR:-$HOME/.local/bin}"
DRY_RUN=0
ASSUME_YES=0
PURGE=0
REMOVE_APP=0

usage() {
  cat <<'EOF'
FOR AI & FOR AI MCP Uninstaller

Usage:
  bash uninstall.sh [options]
  for-ai-uninstall [options]

Options:
  --prefix <dir>    Install home directory (default: ~/.for-ai)
  --bin-dir <dir>   CLI bin directory (default: ~/.local/bin)
  --dry-run         Show what would be removed without making changes
  --yes, -y         Do not prompt for confirmation
  --remove-app      Also move ~/Applications/For AI.app to Trash (macOS)
  --purge           Also remove ~/.for-ai logs/state and ~/Library/Application Support/For_AI
  -h, --help        Show this help message
EOF
}

log() {
  printf '[for-ai-uninstall] %s\n' "$*"
}

fail() {
  printf '[for-ai-uninstall] error: %s\n' "$*" >&2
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
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -y|--yes)
      ASSUME_YES=1
      shift
      ;;
    --remove-app)
      REMOVE_APP=1
      shift
      ;;
    --purge)
      PURGE=1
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
PYTHON_BIN="$(command -v python3 || true)"

SCRIPT_SOURCE="${BASH_SOURCE[0]:-}"
SCRIPT_DIR=""
if [[ -n "$SCRIPT_SOURCE" && -f "$SCRIPT_SOURCE" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_SOURCE")" && pwd)"
fi

MANIFEST_FILE="$FOR_AI_HOME/install-manifest.json"
REPO_DIR="$FOR_AI_HOME/repo"
if [[ -n "$PYTHON_BIN" && -f "$MANIFEST_FILE" ]]; then
  MANIFEST_REPO="$("$PYTHON_BIN" -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('repoDir') or '')" "$MANIFEST_FILE" 2>/dev/null || true)"
  MANIFEST_BIN="$("$PYTHON_BIN" -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('binDir') or '')" "$MANIFEST_FILE" 2>/dev/null || true)"
  if [[ -n "$MANIFEST_REPO" ]]; then
    REPO_DIR="$MANIFEST_REPO"
  fi
  if [[ -n "$MANIFEST_BIN" ]]; then
    BIN_DIR="$MANIFEST_BIN"
  fi
elif [[ -n "$SCRIPT_DIR" && -f "$SCRIPT_DIR/tools/for-ai-bridge/for_ai_mcp_registry.py" ]]; then
  REPO_DIR="$SCRIPT_DIR"
fi

if [[ "$DRY_RUN" -eq 0 && "$ASSUME_YES" -eq 0 && -t 0 ]]; then
  printf 'This will uninstall FOR AI CLI wrappers, LaunchAgents, and MCP client entries.\n'
  if [[ "$PURGE" -eq 1 ]]; then
    printf 'WARNING: --purge will also delete FOR AI local state and logs.\n'
  else
    printf 'User notes and Blue Cloud pairing data will be preserved.\n'
  fi
  printf 'Continue? [y/N] '
  read -r reply
  case "$reply" in
    y|Y|yes|YES) ;;
    *) log "Cancelled."; exit 0 ;;
  esac
fi

run_or_echo() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run] %s\n' "$*"
  else
    "$@"
  fi
}

# 1. Disable auto-update schedule & LaunchAgents
if [[ "$(uname -s)" == "Darwin" ]]; then
  uid_val="$(id -u)"
  for label in com.forai.autoupdate com.rogan.for-ai-connector; do
    plist="$HOME/Library/LaunchAgents/${label}.plist"
    if [[ -f "$plist" ]]; then
      log "Unloading LaunchAgent $label"
      if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '[dry-run] launchctl bootout gui/%s/%s && rm -f %s\n' "$uid_val" "$label" "$plist"
      else
        launchctl bootout "gui/$uid_val/$label" >/dev/null 2>&1 || true
        rm -f "$plist"
      fi
    fi
  done
elif command -v crontab >/dev/null 2>&1; then
  if crontab -l 2>/dev/null | grep -q "# for-ai-autoupdate"; then
    log "Removing FOR AI auto-update cron entry"
    if [[ "$DRY_RUN" -eq 1 ]]; then
      printf '[dry-run] remove # for-ai-autoupdate from crontab\n'
    else
      crontab -l 2>/dev/null | grep -v "# for-ai-autoupdate" | crontab - || true
    fi
  fi
fi

# 2. Unregister MCP entries from AI clients safely
REGISTRY_SCRIPT="$REPO_DIR/tools/for-ai-bridge/for_ai_mcp_registry.py"
if [[ -n "$PYTHON_BIN" && -f "$REGISTRY_SCRIPT" ]]; then
  log "Removing FOR AI MCP entries from AI client configurations..."
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run] %s %s unregister --repo %s\n' "$PYTHON_BIN" "$REGISTRY_SCRIPT" "$REPO_DIR"
  else
    "$PYTHON_BIN" "$REGISTRY_SCRIPT" unregister --repo "$REPO_DIR" >/dev/null
  fi
fi

# 3. Remove CLI wrappers from BIN_DIR
WRAPPERS=(
  for-ai-mcp
  for-ai-takeover-mcp
  for-ai-connector
  for-ai-call
  for-ai-todos
  for-ai-todo-done-local
  for-ai-update
  for-ai-uninstall
)
for w in "${WRAPPERS[@]}"; do
  target="$BIN_DIR/$w"
  if [[ -e "$target" || -L "$target" ]]; then
    log "Removing CLI command $target"
    run_or_echo rm -f "$target"
  fi
done

# 4. Remove installed skills
for skill_root in "$HOME/.gemini/config/skills" "$HOME/.codex/skills"; do
  for skill_name in auto-for-ai for-ai-connect; do
    if [[ -d "$skill_root/$skill_name" ]]; then
      log "Removing skill $skill_root/$skill_name"
      run_or_echo rm -rf "$skill_root/$skill_name"
    fi
  done
done

# 5. Optionally move ~/Applications/For AI.app to Trash
APP_PATH="$HOME/Applications/For AI.app"
if [[ "$REMOVE_APP" -eq 1 && -d "$APP_PATH" && "$(uname -s)" == "Darwin" ]]; then
  log "Moving $APP_PATH to Trash..."
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run] trash %s\n' "$APP_PATH"
  else
    /usr/bin/osascript -l JavaScript - "$APP_PATH" <<'JXA'
ObjC.import("Foundation");
function run(argv) {
  $.NSFileManager.defaultManager.trashItemAtURLResultingItemURLError(
    $.NSURL.fileURLWithPath(argv[0]), null, null
  );
}
JXA
  fi
fi

# 6. Remove cloned repo under $FOR_AI_HOME/repo and installer state
if [[ -d "$FOR_AI_HOME/repo" ]]; then
  log "Removing cloned repository $FOR_AI_HOME/repo"
  run_or_echo rm -rf "$FOR_AI_HOME/repo"
fi
for meta in "$FOR_AI_HOME/install-manifest.json" "$FOR_AI_HOME/update-state.json"; do
  if [[ -f "$meta" ]]; then
    run_or_echo rm -f "$meta"
  fi
done

if [[ "$PURGE" -eq 1 ]]; then
  if [[ -d "$FOR_AI_HOME" ]]; then
    log "Purging $FOR_AI_HOME"
    run_or_echo rm -rf "$FOR_AI_HOME"
  fi
  SUPPORT_DIR="$HOME/Library/Application Support/For_AI"
  if [[ -d "$SUPPORT_DIR" ]]; then
    log "Purging $SUPPORT_DIR"
    run_or_echo rm -rf "$SUPPORT_DIR"
  fi
elif [[ -d "$FOR_AI_HOME" ]]; then
  run_or_echo rmdir "$FOR_AI_HOME/logs" 2>/dev/null || true
  run_or_echo rmdir "$FOR_AI_HOME" 2>/dev/null || true
fi

log "✓ FOR AI & FOR AI MCP uninstalled."
