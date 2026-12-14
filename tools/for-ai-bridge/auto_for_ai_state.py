#!/usr/bin/env python3
"""Shared persistent Pause/Resume state for Auto For AI.

Synchronizes `auto_for_ai_state.json` between:
1. For AI.app's macOS App Sandbox Application Support directory
2. Non-sandboxed For_AI Application Support directory (CLI / watchers / MCP)
"""

from __future__ import annotations

import json
import os
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional


def state_file_paths() -> List[Path]:
    override = (os.environ.get("FOR_AI_AUTO_STATE_FILE") or "").strip()
    if override:
        return [Path(override).expanduser()]

    if sys.platform == "darwin":
        home = Path.home()
        return [
            home
            / "Library/Containers/com.rogan.memosquare/Data/Library/Application Support/com.rogan.memosquare/auto_for_ai_state.json",
            home / "Library/Application Support/For_AI/auto_for_ai_state.json",
        ]
    if sys.platform.startswith("win"):
        local_app = Path(os.environ.get("LOCALAPPDATA") or (Path.home() / "AppData/Local"))
        return [local_app / "For_AI/auto_for_ai_state.json"]
    return [Path.home() / ".local/share/for_ai/auto_for_ai_state.json"]


def _default_state() -> Dict[str, Any]:
    return {
        "version": 1,
        "paused": False,
        "pausedAt": None,
        "pauseReason": None,
        "pausedBy": None,
        "resumedAt": None,
        "resumedBy": None,
        "onlychatPaused": True,
        "onlychatPausedAt": None,
        "onlychatPauseReason": "OnlyChat/Omnichat 독립 일시정지 기본값",
        "onlychatPausedBy": "system",
        "onlychatResumedAt": None,
        "onlychatResumedBy": None,
        "updatedAtMs": 0,
    }


def _atomic_write_json(path: Path, payload: Dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, ensure_ascii=False, indent=2)
            fh.write("\n")
        os.replace(tmp_name, path)
    finally:
        if os.path.exists(tmp_name):
            try:
                os.unlink(tmp_name)
            except OSError:
                pass


def read_auto_for_ai_state(paths: Optional[List[Path]] = None) -> Dict[str, Any]:
    candidates = paths or state_file_paths()
    best: Optional[Dict[str, Any]] = None
    best_ts = -1
    for path in candidates:
        if not path.exists():
            continue
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            continue
        if not isinstance(raw, dict):
            continue
        ts = int(raw.get("updatedAtMs") or 0)
        if best is None or ts >= best_ts:
            merged = _default_state()
            merged.update(raw)
            merged["paused"] = bool(merged.get("paused"))
            merged["onlychatPaused"] = bool(merged.get("onlychatPaused", True))
            merged["updatedAtMs"] = ts
            best = merged
            best_ts = ts
    return best if best is not None else _default_state()


def set_auto_for_ai_paused(
    paused: bool,
    *,
    reason: str = "",
    actor: str = "user",
    paths: Optional[List[Path]] = None,
) -> Dict[str, Any]:
    now = datetime.now(timezone.utc)
    now_iso = now.isoformat().replace("+00:00", "Z")
    now_ms = int(time.time() * 1000)
    current = read_auto_for_ai_state(paths=paths)
    updated = dict(current)
    updated["version"] = 1
    updated["paused"] = bool(paused)
    updated["updatedAtMs"] = now_ms
    if paused:
        updated["pausedAt"] = now_iso
        updated["pauseReason"] = (reason or "").strip() or "사용자 일시중지"
        updated["pausedBy"] = (actor or "").strip() or "user"
    else:
        updated["resumedAt"] = now_iso
        updated["resumedBy"] = (actor or "").strip() or "user"

    for path in (paths or state_file_paths()):
        _atomic_write_json(path, updated)
    return updated


def set_onlychat_paused(
    paused: bool,
    *,
    reason: str = "",
    actor: str = "user",
    paths: Optional[List[Path]] = None,
) -> Dict[str, Any]:
    """Pause or resume OnlyChat/Omnichat sync independently from Auto For AI MCP."""
    now = datetime.now(timezone.utc)
    now_iso = now.isoformat().replace("+00:00", "Z")
    now_ms = int(time.time() * 1000)
    current = read_auto_for_ai_state(paths=paths)
    updated = dict(current)
    updated["version"] = 1
    updated["onlychatPaused"] = bool(paused)
    updated["updatedAtMs"] = now_ms
    if paused:
        updated["onlychatPausedAt"] = now_iso
        updated["onlychatPauseReason"] = (reason or "").strip() or "OnlyChat/Omnichat 일시중지"
        updated["onlychatPausedBy"] = (actor or "").strip() or "user"
    else:
        updated["onlychatResumedAt"] = now_iso
        updated["onlychatResumedBy"] = (actor or "").strip() or "user"

    for path in (paths or state_file_paths()):
        _atomic_write_json(path, updated)
    return updated


def config_file_paths() -> List[Path]:
    override = (os.environ.get("FOR_AI_AUTO_CONFIG_FILE") or "").strip()
    if override:
        return [Path(override).expanduser()]
    return [p.with_name("auto_for_ai_config.json") for p in state_file_paths()]


VALID_EXECUTION_MODES = ("onlychat", "agent", "auto")
VALID_AGENT_RUNNERS = ("auto", "antigravity", "mcp_self", "codex", "claude", "dsh", "gemini")


def _default_config() -> Dict[str, Any]:
    return {
        "version": 1,
        "executionMode": "agent",
        "agentRunner": "auto",
        "autoContinue": True,
        "defaultDurationMinutes": 10,
        "sessionMode": "per_feature",
        "defaultDifficulty": "low",
        "defaultModel": None,
        "defaultTierId": None,
        "preferredModels": [],
        "excludedModels": [],
        "difficultyTiers": {
            "low": {"tierId": None, "model": None, "provider": None},
            "medium": {"tierId": None, "model": None, "provider": None},
            "high": {"tierId": None, "model": None, "provider": None},
        },
        "updatedAtMs": 0,
        "updatedBy": None,
    }


def read_auto_for_ai_config(paths: Optional[List[Path]] = None) -> Dict[str, Any]:
    candidates = paths or config_file_paths()
    best: Optional[Dict[str, Any]] = None
    best_ts = -1
    for path in candidates:
        if not path.exists():
            continue
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            continue
        if not isinstance(raw, dict):
            continue
        ts = int(raw.get("updatedAtMs") or 0)
        if best is None or ts >= best_ts:
            merged = _default_config()
            raw_tiers = raw.get("difficultyTiers")
            if isinstance(raw_tiers, dict):
                for lvl in ("low", "medium", "high"):
                    if isinstance(raw_tiers.get(lvl), dict):
                        merged["difficultyTiers"][lvl].update(raw_tiers[lvl])
            for k, v in raw.items():
                if k != "difficultyTiers":
                    merged[k] = v
            merged["updatedAtMs"] = ts
            best = merged
            best_ts = ts
    return best if best is not None else _default_config()


def update_auto_for_ai_config(
    patch: Dict[str, Any],
    *,
    actor: str = "mcp",
    paths: Optional[List[Path]] = None,
) -> Dict[str, Any]:
    current = read_auto_for_ai_config(paths=paths)
    updated = dict(current)
    updated["difficultyTiers"] = {
        lvl: dict(current["difficultyTiers"].get(lvl) or {})
        for lvl in ("low", "medium", "high")
    }
    if "executionMode" in patch and patch["executionMode"] in VALID_EXECUTION_MODES:
        updated["executionMode"] = patch["executionMode"]
    if "agentRunner" in patch and patch["agentRunner"] in VALID_AGENT_RUNNERS:
        updated["agentRunner"] = patch["agentRunner"]
    if "autoContinue" in patch:
        updated["autoContinue"] = bool(patch["autoContinue"])
    if "defaultDurationMinutes" in patch and patch["defaultDurationMinutes"] is not None:
        try:
            mins = int(patch["defaultDurationMinutes"])
            if mins > 0:
                updated["defaultDurationMinutes"] = mins
        except (TypeError, ValueError):
            pass
    if "sessionMode" in patch and patch["sessionMode"] in ("per_feature", "reuse"):
        updated["sessionMode"] = patch["sessionMode"]
    if "defaultDifficulty" in patch and patch["defaultDifficulty"] in ("low", "medium", "high"):
        updated["defaultDifficulty"] = patch["defaultDifficulty"]
    for key in ("defaultModel", "defaultTierId"):
        if key in patch:
            val = patch[key]
            updated[key] = str(val).strip() if val else None
    for key in ("preferredModels", "excludedModels"):
        if key in patch and isinstance(patch[key], list):
            updated[key] = [str(x).strip() for x in patch[key] if str(x).strip()]
    if isinstance(patch.get("difficultyTiers"), dict):
        for lvl in ("low", "medium", "high"):
            tier_patch = patch["difficultyTiers"].get(lvl)
            if isinstance(tier_patch, dict):
                for tk in ("tierId", "model", "provider"):
                    if tk in tier_patch:
                        tv = tier_patch[tk]
                        updated["difficultyTiers"][lvl][tk] = str(tv).strip() if tv else None
    updated["updatedAtMs"] = int(time.time() * 1000)
    updated["updatedBy"] = (actor or "").strip() or "mcp"
    for path in (paths or config_file_paths()):
        _atomic_write_json(path, updated)
    return updated
