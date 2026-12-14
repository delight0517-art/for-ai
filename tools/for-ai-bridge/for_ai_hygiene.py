#!/usr/bin/env python3
"""For AI note hygiene: backup, deduplicate, prune completed items, and archive empty notes."""
from __future__ import annotations

import datetime as dt
import json
import platform
import re
import socket
import sys
from pathlib import Path
from typing import Any, Dict, List, Tuple

BRIDGE_DIR = Path(__file__).resolve().parent
if str(BRIDGE_DIR) not in sys.path:
    sys.path.insert(0, str(BRIDGE_DIR))

import for_ai_auto_doctor as doctor_mod  # noqa: E402
import for_ai_onlychat_sync as sync_mod  # noqa: E402

SUPPORT_DIR = Path.home() / "Library" / "Application Support" / "For_AI"
BACKUP_DIR = SUPPORT_DIR / "backups"

DONE_ITEM_RE = re.compile(r"^\s*(?:[-*]|\d+[.)])\s+\[(x|X)\]\s+.*$")
PENDING_ITEM_RE = re.compile(r"^\s*(?:[-*]|\d+[.)])\s+\[ \]\s+(.+?)\s*$")


def _utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


def backup_notes(notes: List[Dict[str, Any]], label: str = "hygiene") -> Path:
    BACKUP_DIR.mkdir(parents=True, exist_ok=True)
    ts = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    path = BACKUP_DIR / f"notes-{label}-{ts}.json"
    path.write_text(json.dumps({"backedUpAt": _utc_now(), "count": len(notes), "notes": notes}, ensure_ascii=False, indent=2), encoding="utf-8")
    return path


def clean_note_body(body: str) -> Tuple[str, Dict[str, int]]:
    """Remove completed checklist items, deduplicate pending items, and collapse blank lines."""
    lines = str(body or "").splitlines()
    out: List[str] = []
    seen_pending: set[str] = set()
    removed_done = 0
    removed_dup = 0
    in_auto_footer = False

    for line in lines:
        stripped = line.strip()
        unboxed = re.sub(r"^(?:[-*]\s*\[[ xX]\]\s*)?", "", stripped)
        if unboxed.startswith("─── 🤖 Auto FOR AI"):
            in_auto_footer = True
            if stripped != unboxed:
                # Strip accidental checkbox wrapper from Auto FOR AI footer banner.
                out.append(unboxed)
            else:
                out.append(line.rstrip())
            continue
        if in_auto_footer:
            if stripped.startswith("─"):
                in_auto_footer = False
            out.append(line.rstrip())
            continue
        if (
            unboxed.startswith("[Auto FOR AI 상태]")
            or re.match(r"^상태\s*:\s*[✅⏸️❌🔄⚠️⏳📋📥]", unboxed)
            or re.match(r"^(?:모델/실행|비고|마지막\s*업데이트|처리\s*시각)\s*:", unboxed)
        ):
            out.append(unboxed if stripped != unboxed else line.rstrip())
            continue
        if DONE_ITEM_RE.match(line):
            removed_done += 1
            continue
        m = PENDING_ITEM_RE.match(line)
        if m:
            raw_text = m.group(1).strip()
            if re.match(r"^[─—\-=_]{3,}$", raw_text):
                out.append(raw_text)
                continue
            norm = re.sub(r"\s+", " ", raw_text.lower())
            if norm in seen_pending:
                removed_dup += 1
                continue
            seen_pending.add(norm)
        out.append(line.rstrip())

    # Collapse 3+ consecutive blank lines into 2
    collapsed: List[str] = []
    blank_run = 0
    for line in out:
        if not line.strip():
            blank_run += 1
            if blank_run <= 2:
                collapsed.append("")
        else:
            blank_run = 0
            collapsed.append(line)

    cleaned = "\n".join(collapsed).strip()
    return cleaned, {"removedDone": removed_done, "removedDup": removed_dup, "pendingCount": len(seen_pending)}


def cleanup_notes(*, dry_run: bool = False, delete_empty: bool = True) -> Dict[str, Any]:
    token = sync_mod.discover_bluecloud_token()
    if not token:
        return {"ok": False, "error": "BlueCloud token not found"}

    notes = sync_mod.api_request("GET", "/api/user/notes-sync", token).get("notes") or []
    backup_path = backup_notes(notes, label="dryrun" if dry_run else "cleanup") if notes else None

    now_utc = _utc_now()
    plat = "macos" if platform.system() == "Darwin" else platform.system().lower()
    device_id = socket.gethostname()

    updated_notes: List[Dict[str, Any]] = []
    deleted_ids: List[str] = []
    stats = {
        "notesBefore": len(notes),
        "notesUpdated": 0,
        "notesDeleted": 0,
        "removedDoneItems": 0,
        "removedDupItems": 0,
    }

    for note in notes:
        nid = str(note.get("id") or "")
        old_body = str(note.get("body") or "")
        new_body, info = clean_note_body(old_body)
        stats["removedDoneItems"] += info["removedDone"]
        stats["removedDupItems"] += info["removedDup"]

        if delete_empty and info["pendingCount"] == 0:
            deleted_ids.append(nid)
            stats["notesDeleted"] += 1
            continue

        if new_body != old_body.strip():
            updated = dict(note)
            updated["body"] = new_body
            updated["updatedAt"] = now_utc
            updated["lastModifiedByDevice"] = device_id
            updated["lastModifiedByPlatform"] = plat
            updated_notes.append(updated)
            stats["notesUpdated"] += 1

    if not dry_run and (updated_notes or deleted_ids):
        sync_mod.api_request(
            "POST",
            "/api/user/notes-sync",
            token,
            payload={
                "notes": updated_notes,
                "deletedIds": deleted_ids,
                "deviceId": device_id,
                "platform": plat,
                "updatedAt": now_utc,
            },
        )
        doctor_mod.sync_task_ledger()

    return {
        "ok": True,
        "dryRun": dry_run,
        "backupPath": str(backup_path) if backup_path else None,
        **stats,
        "notesAfter": len(notes) - stats["notesDeleted"],
    }


if __name__ == "__main__":
    import argparse
    p = argparse.ArgumentParser(description="Clean up For AI notes in BlueCloud")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--keep-empty", action="store_true")
    ns = p.parse_args()
    print(json.dumps(cleanup_notes(dry_run=ns.dry_run, delete_empty=not ns.keep_empty), ensure_ascii=False, indent=2))
