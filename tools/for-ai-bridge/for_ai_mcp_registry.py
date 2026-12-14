#!/usr/bin/env python3
"""Idempotent MCP client registration/unregistration helper for FOR AI & FOR AI MCP.

Safely adds or removes `for-ai`, `auto-for-ai`, and `for-ai-takeover` MCP server
entries in Antigravity, Codex CLI, Claude Desktop, Claude Code, and Cursor
without disturbing unrelated MCP servers or settings.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

FOR_AI_SERVER_KEYS = ("for-ai", "auto-for-ai", "for-ai-takeover")
REMOVABLE_SERVER_KEYS = ("for-ai", "for-ai-connector", "auto-for-ai", "for-ai-takeover")


def build_server_specs(
    repo_dir: Path,
    *,
    python_bin: str = "",
    node_bin: str = "",
) -> Dict[str, Dict[str, Any]]:
    py = python_bin or shutil.which("python3") or sys.executable or "/usr/bin/python3"
    nd = node_bin or shutil.which("node") or "node"
    bridge_dir = repo_dir / "tools" / "for-ai-bridge"
    connector_dir = repo_dir / "tools" / "for-ai-connector"
    return {
        "for-ai": {
            "command": nd,
            "args": [str(connector_dir / "bridge.cjs"), "mcp"],
        },
        "auto-for-ai": {
            "command": py,
            "args": [str(bridge_dir / "auto_for_ai_mcp.py")],
        },
        "for-ai-takeover": {
            "command": py,
            "args": [str(bridge_dir / "for_ai_takeover_mcp.py")],
        },
    }


def _backup_file(path: Path) -> None:
    if path.exists():
        bak = path.with_name(path.name + ".for-ai.bak")
        shutil.copy2(path, bak)


def _update_json_mcp(
    path: Path,
    specs: Dict[str, Dict[str, Any]],
    *,
    create_if_missing: bool = False,
    remove: bool = False,
) -> Tuple[bool, str]:
    if not path.exists() and not create_if_missing:
        return False, "not_present"
    data: Dict[str, Any] = {}
    if path.exists():
        raw = path.read_text(encoding="utf-8").strip()
        if raw:
            data = json.loads(raw)
        if not isinstance(data, dict):
            return False, "invalid_json_root"

    servers = data.get("mcpServers")
    if servers is None:
        if remove:
            return False, "no_mcp_servers"
        servers = {}
        data["mcpServers"] = servers
    if not isinstance(servers, dict):
        return False, "invalid_mcp_servers"

    changed = False
    if remove:
        for key in REMOVABLE_SERVER_KEYS:
            if key in servers:
                del servers[key]
                changed = True
    else:
        for key, spec in specs.items():
            target = dict(spec)
            if "disabled" not in target and path.name == "mcp_config.json":
                target["disabled"] = False
            if servers.get(key) != target:
                servers[key] = target
                changed = True

    if not changed:
        return False, "unchanged"

    path.parent.mkdir(parents=True, exist_ok=True)
    _backup_file(path)
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return True, "removed" if remove else "updated"


def _toml_quote(value: str) -> str:
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def _format_toml_section(key: str, spec: Dict[str, Any]) -> str:
    args_str = ", ".join(_toml_quote(str(a)) for a in spec.get("args") or [])
    return (
        f"[mcp_servers.{key}]\n"
        f"command = {_toml_quote(str(spec['command']))}\n"
        f"args = [{args_str}]\n"
    )


def _strip_toml_mcp_section(text: str, key: str) -> Tuple[str, bool]:
    lines = text.splitlines(keepends=True)
    header_re = re.compile(rf"^\s*\[mcp_servers\.{re.escape(key)}\]\s*(?:#.*)?$")
    any_header_re = re.compile(r"^\s*\[[^\]]+\]\s*(?:#.*)?$")
    out: List[str] = []
    skipping = False
    removed = False
    for line in lines:
        if header_re.match(line):
            skipping = True
            removed = True
            continue
        if skipping and any_header_re.match(line):
            skipping = False
        if not skipping:
            out.append(line)
    result = "".join(out)
    result = re.sub(r"\n{3,}", "\n\n", result)
    return result, removed


def _update_codex_toml(
    path: Path,
    specs: Dict[str, Dict[str, Any]],
    *,
    create_if_missing: bool = False,
    remove: bool = False,
) -> Tuple[bool, str]:
    if not path.exists() and not create_if_missing:
        return False, "not_present"
    original = path.read_text(encoding="utf-8") if path.exists() else ""
    text = original
    changed = False

    if remove:
        for key in REMOVABLE_SERVER_KEYS:
            text, removed = _strip_toml_mcp_section(text, key)
            if removed:
                changed = True
    else:
        for key, spec in specs.items():
            text, _ = _strip_toml_mcp_section(text, key)
            section = _format_toml_section(key, spec)
            if text and not text.endswith("\n"):
                text += "\n"
            if text and not text.endswith("\n\n"):
                text += "\n"
            text += section
        changed = text != original

    if not changed:
        return False, "unchanged"

    path.parent.mkdir(parents=True, exist_ok=True)
    _backup_file(path)
    path.write_text(text.rstrip() + "\n", encoding="utf-8")
    return True, "removed" if remove else "updated"


def client_targets(home: Optional[Path] = None) -> List[Dict[str, Any]]:
    h = home or Path.home()
    return [
        {
            "id": "antigravity",
            "format": "json",
            "path": h / ".gemini" / "config" / "mcp_config.json",
            "detectDir": h / ".gemini",
        },
        {
            "id": "gemini-cli",
            "format": "json",
            "path": h / ".gemini" / "settings.json",
            "detectDir": h / ".gemini" / "settings.json",
        },
        {
            "id": "codex",
            "format": "toml",
            "path": h / ".codex" / "config.toml",
            "detectDir": h / ".codex",
        },
        {
            "id": "claude-desktop",
            "format": "json",
            "path": h / "Library" / "Application Support" / "Claude" / "claude_desktop_config.json",
            "detectDir": h / "Library" / "Application Support" / "Claude",
        },
        {
            "id": "claude-code",
            "format": "json",
            "path": h / ".claude.json",
            "detectDir": h / ".claude.json",
        },
        {
            "id": "cursor",
            "format": "json",
            "path": h / ".cursor" / "mcp.json",
            "detectDir": h / ".cursor",
        },
    ]


def apply_mcp_registration(
    repo_dir: Path,
    *,
    remove: bool = False,
    clients: Optional[List[str]] = None,
    python_bin: str = "",
    node_bin: str = "",
    home: Optional[Path] = None,
) -> Dict[str, Any]:
    h = home or Path.home()
    specs = build_server_specs(repo_dir, python_bin=python_bin, node_bin=node_bin)
    selected = {c.strip().lower() for c in (clients or []) if c.strip()}
    results: List[Dict[str, Any]] = []

    for target in client_targets(h):
        tid = target["id"]
        path = target["path"]
        if selected and "all" not in selected and tid not in selected:
            continue
        detected = target["detectDir"].exists()
        create = bool(not remove and (detected or tid in selected))
        if remove and not path.exists():
            results.append({"client": tid, "path": str(path), "changed": False, "status": "not_present"})
            continue
        if not remove and not detected and tid not in selected:
            results.append({"client": tid, "path": str(path), "changed": False, "status": "client_not_detected"})
            continue

        if target["format"] == "toml":
            changed, status = _update_codex_toml(path, specs, create_if_missing=create, remove=remove)
        else:
            changed, status = _update_json_mcp(path, specs, create_if_missing=create, remove=remove)
        results.append({"client": tid, "path": str(path), "changed": changed, "status": status})

    return {
        "ok": True,
        "action": "unregister" if remove else "register",
        "servers": list(specs.keys()),
        "results": results,
    }


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Register or unregister FOR AI MCP servers")
    parser.add_argument("action", choices=["register", "unregister"])
    parser.add_argument("--repo", required=True, help="Path to FOR AI repository")
    parser.add_argument("--clients", default="", help="Comma-separated client IDs (or 'all')")
    parser.add_argument("--python", default="", help="Python binary path")
    parser.add_argument("--node", default="", help="Node.js binary path")
    args = parser.parse_args(argv)

    clients = [c for c in args.clients.split(",") if c.strip()] if args.clients else None
    out = apply_mcp_registration(
        Path(args.repo).expanduser().resolve(),
        remove=(args.action == "unregister"),
        clients=clients,
        python_bin=args.python,
        node_bin=args.node,
    )
    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
