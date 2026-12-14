# FOR AI & FOR AI MCP

**FOR AI** (`1 for AI` / MemoSquare) is a cross-platform AI-native note, TODO queue, and remote execution hub (Flutter + Rust core + Python/Node.js MCP suite) that connects your notes, cross-device tasks, and AI coding agents (**Antigravity**, **Codex CLI**, **Claude Desktop / Claude Code**, **Cursor**) over standard stdio MCP.

> **Open-source by GeunHu Kim (김근후)** · MIT License  
> Repository: `https://github.com/delight0517-art/for-ai`

---

## Components

| Component | Description | Runtime |
| --- | --- | --- |
| **`auto-for-ai` MCP** (`tools/for-ai-bridge/auto_for_ai_mcp.py`) | Inspect/pause/resume Auto FOR AI, list cross-device tasks, normalize unformatted notes into `- [ ]` checklists, mark items done/failed, run health checks (`auto_for_ai_doctor`), and check/apply self-updates. | Python 3.9+ |
| **`for-ai-takeover` MCP** (`tools/for-ai-bridge/for_ai_takeover_mcp.py`) | Inspect For AI notes & pending checklists, tail watcher/handoff logs, and mark items directly without external orchestrators. | Python 3.9+ |
| **`for-ai` MCP & Connector** (`tools/for-ai-connector/bridge.cjs`) | Pair local workspace with For AI app, query/toggle local & cloud TODOs (`for-ai-todos`), read/write drafts with CAS revision checks, and manage feedback receipts. | Node.js 18+ |
| **FOR AI Desktop / Mobile App** (`lib/`, `crates/for_ai_core`) | Native Apple Notes-style workspace for macOS (`lib/for_ai_mac_main.dart`), Windows (`lib/for_ai_windows_main.dart`), iOS, and Android, accelerated by a Rust FFI core. | Flutter + Rust |

---

## Quick Install (1-Command)

### macOS / Linux

```bash
curl -fsSL https://raw.githubusercontent.com/delight0517-art/for-ai/main/install.sh | bash
```

Or install from a local git clone:

```bash
git clone https://github.com/delight0517-art/for-ai.git ~/.for-ai/repo
bash ~/.for-ai/repo/install.sh
```

### What `install.sh` does

1. Clones (or updates) the repository into `~/.for-ai/repo` (override with `--prefix <dir>`).
2. Builds the optional Rust native library (`libfor_ai_core.dylib`) on macOS if `cargo` is installed (falls back to pure Python otherwise; skip with `--no-rust`).
3. Installs CLI wrappers into `~/.local/bin` (override with `--bin-dir <dir>`):
   - `for-ai-mcp` (`auto-for-ai` MCP stdio server)
   - `for-ai-takeover-mcp` (`for-ai-takeover` MCP stdio server)
   - `for-ai-connector` / `for-ai-call` / `for-ai-todos` / `for-ai-todo-done-local`
   - `for-ai-update` (update checker & auto-updater)
   - `for-ai-uninstall` (clean uninstaller)
4. Installs `auto-for-ai` and `for-ai-connect` agent skills into detected `~/.gemini/config/skills` and `~/.codex/skills`.
5. Automatically registers `for-ai`, `auto-for-ai`, and `for-ai-takeover` in detected AI clients (with `.for-ai.bak` backups; existing unrelated servers are preserved):
   - **Antigravity**: `~/.gemini/config/mcp_config.json`
   - **Gemini CLI**: `~/.gemini/settings.json`
   - **Codex CLI**: `~/.codex/config.toml`
   - **Claude Desktop**: `~/Library/Application Support/Claude/claude_desktop_config.json`
   - **Claude Code**: `~/.claude.json`
   - **Cursor**: `~/.cursor/mcp.json`
6. Enables periodic background auto-updates every 6 hours (macOS `LaunchAgent` `com.forai.autoupdate` or Linux `crontab`; disable with `--no-auto-update`).

### Useful Installer Options

```bash
# Install MCP + CLI + build & install ~/Applications/For AI.app (macOS, requires Flutter + Xcode)
bash install.sh --with-app

# Register only specific MCP clients
bash install.sh --clients antigravity,codex

# Install without background auto-update or without modifying MCP configs
bash install.sh --no-auto-update --no-mcp
```

Make sure `~/.local/bin` is on your `PATH`:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

---

## MCP Client Configuration (Manual Reference)

If you passed `--no-mcp` or use another MCP-compatible client, add these entries manually:

### JSON (`mcp_config.json` / `claude_desktop_config.json` / `.cursor/mcp.json`)

```json
{
  "mcpServers": {
    "for-ai": {
      "command": "node",
      "args": ["~/.for-ai/repo/tools/for-ai-connector/bridge.cjs", "mcp"]
    },
    "auto-for-ai": {
      "command": "python3",
      "args": ["~/.for-ai/repo/tools/for-ai-bridge/auto_for_ai_mcp.py"]
    },
    "for-ai-takeover": {
      "command": "python3",
      "args": ["~/.for-ai/repo/tools/for-ai-bridge/for_ai_takeover_mcp.py"]
    }
  }
}
```

> Note: Replace `~` with your full `$HOME` path if your MCP client does not expand `~` (the automated `install.sh` writes absolute paths automatically).

### TOML (`~/.codex/config.toml`)

```toml
[mcp_servers.for-ai]
command = "node"
args = ["/path/to/.for-ai/repo/tools/for-ai-connector/bridge.cjs", "mcp"]

[mcp_servers.auto-for-ai]
command = "python3"
args = ["/path/to/.for-ai/repo/tools/for-ai-bridge/auto_for_ai_mcp.py"]

[mcp_servers.for-ai-takeover]
command = "python3"
args = ["/path/to/.for-ai/repo/tools/for-ai-bridge/for_ai_takeover_mcp.py"]
```

### Multi-Project Mapping (`~/.config/for-ai/projects.json`)

To route `[project:<slug>]` TODOs and handoffs to your own local repositories, create `~/.config/for-ai/projects.json`:

```json
{
  "for_ai": "/path/to/for-ai",
  "my_app": "/path/to/my-app"
}
```

---

## Auto-Update (`for-ai-update` & `update.sh`)

FOR AI includes both a CLI/background auto-updater and in-MCP update tools (`auto_for_ai_check_update`, `auto_for_ai_apply_update`).

```bash
# Check current installation and auto-update status
for-ai-update --status

# Check remote repository for available updates (read-only)
for-ai-update --check

# Apply available updates (fast-forward only, re-syncs CLI wrappers & Rust core if needed)
for-ai-update --apply

# Enable / disable background auto-updates (default: every 6 hours)
for-ai-update --enable-auto --interval 6
for-ai-update --disable-auto
```

- Dirty local working trees are **never overwritten** unless `--force` is explicitly passed.
- Update logs and state are stored in `~/.for-ai/logs/update.log` and `~/.for-ai/update-state.json`.
- Set `FOR_AI_NO_AUTO_UPDATE=1` or `FOR_AI_NO_UPDATE_CHECK=1` to disable background update checks.

---

## Uninstall (`uninstall.sh` / `for-ai-uninstall`)

```bash
# Preview what would be removed
for-ai-uninstall --dry-run

# Uninstall CLI wrappers, LaunchAgents/cron, skills, cloned repo, and FOR AI MCP entries
# (Preserves your user notes and Blue Cloud pairing data)
for-ai-uninstall --yes

# Also move ~/Applications/For AI.app to Trash (macOS)
for-ai-uninstall --yes --remove-app

# Remove everything including ~/.for-ai logs/state and ~/Library/Application Support/For_AI
for-ai-uninstall --yes --purge
```

Or run directly from a repository checkout:

```bash
bash uninstall.sh --yes
```

---

## Building the FOR AI App (Flutter)

### macOS

```bash
flutter pub get
flutter build macos --release -t lib/for_ai_mac_main.dart
```

### Windows

```bat
flutter pub get
flutter run -d windows -t lib/for_ai_windows_main.dart
```

### Optional Google Drive / Firebase OAuth Setup

Configure local OAuth values in `macos/Runner/Configs/AppInfo.xcconfig` (or use `./scripts/configure_google_macos.sh /path/to/GoogleService-Info.plist`):

```xcconfig
GOOGLE_CLIENT_ID = your_ios_client_id.apps.googleusercontent.com
GOOGLE_SERVER_CLIENT_ID = your_web_client_id.apps.googleusercontent.com
GOOGLE_REVERSED_CLIENT_ID = com.googleusercontent.apps.your_ios_client_id
```

---

## Running Tests

```bash
# Python MCP, bridge, updater, and installer tests
python3 -m unittest discover -s tools/for-ai-bridge -p "test_*.py" -v

# Node.js connector & MCP CLI tests
node --test tools/for-ai-connector/bridge.test.cjs tools/for-ai-connector/call-mcp.test.cjs

# Flutter tests
flutter test
```

---

## License

MIT License — see [LICENSE](LICENSE).
