#!/usr/bin/env python3
"""
Bidirectional Mac <-> Windows synchronization pipeline for `plover_steno`.

Provides Mac-side (and symmetric Windows-side) commands to:
  - `pull`: Fetch Windows `plover_steno` handoffs & related Blue Cloud notes,
    download attachments safely, and persist structured `windows_updates.json` +
    `windows_updates.md` summaries for local inspection.
  - `inspect`: Read cached `windows_updates.json` and sync state offline.
  - `push`: Package Mac-side `plover_steno` planning/code/patch changes (files or
    directories) and send them to Windows via Blue Cloud Handoff (`project=plover_steno`),
    optionally completing a pulled Windows handoff or forwarding to OnlyChat.
  - `status`: Report bidirectional sync state, counts, and rate-limit backoff.

Never prints tokens or secrets. Respects Blue Cloud 429 backoff.
"""

import argparse
import hashlib
import json
import os
import shutil
import socket
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from for_ai_cross_os_sync import (
    _active_rate_limit_retry_at_ms,
    _atomic_write_json,
    _format_kst_iso,
)
from for_ai_handoff import (
    api_request,
    current_platform,
    discover_bluecloud_token,
    download_attachment,
    notify_agent_mailbox,
    time_now_iso,
    upload_attachment,
)
from for_ai_onlychat_sync import (
    PLOVER_TUTOR_ROUTING_PROFILE,
    _match_app_id_text,
    build_onlychat_ipc_envelope,
    discover_onlychat_endpoint,
    discover_onlychat_token,
    post_to_onlychat,
    select_low_cost_tutor_model,
)

PROJECT_ID = "plover_steno"
ONLYCHAT_DEFAULT_PORT = 8899
ONLYCHAT_DEFAULT_ENDPOINT = f"http://127.0.0.1:{ONLYCHAT_DEFAULT_PORT}"


def get_plover_tutor_routing_profile() -> Dict[str, Any]:
    """Return a deep copy of the canonical low-cost tutor routing profile."""
    return json.loads(json.dumps(PLOVER_TUTOR_ROUTING_PROFILE))


def fetch_onlychat_status(
    endpoint: Optional[str] = None,
    timeout_sec: float = 2.0,
) -> Optional[Dict[str, Any]]:
    """Fetch read-only /api/status from OnlyChat (default 127.0.0.1:8899)."""
    ep = (endpoint or discover_onlychat_endpoint() or ONLYCHAT_DEFAULT_ENDPOINT).rstrip("/")
    req = urllib.request.Request(f"{ep}/api/status", method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout_sec) as resp:
            raw = resp.read().decode("utf-8", "replace")
            data = json.loads(raw)
            return data if isinstance(data, dict) else None
    except Exception:
        return None


def build_plover_tutor_query_envelope(
    question: str,
    checkpoint_id: str = "",
    context: str = "",
    status_payload: Optional[Dict[str, Any]] = None,
    profile: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """Build an IPC/HTTP envelope for a plover_steno tutor query routed via only_chat + aieb."""
    prof = json.loads(json.dumps(profile or PLOVER_TUTOR_ROUTING_PROFILE))
    selected = select_low_cost_tutor_model(status_payload, prof)
    payload = {
        "appId": PROJECT_ID,
        "taskScope": prof.get("taskScope", "steno_tutor_qa"),
        "checkpointId": checkpoint_id.strip(),
        "question": question.strip(),
        "context": context.strip(),
        "routingProfile": prof,
        "selectedRoute": selected,
    }
    return build_onlychat_ipc_envelope(
        action="tutor_query",
        payload=payload,
        source=PROJECT_ID,
        target="only_chat",
        router_target="aieb",
    )


def send_plover_tutor_query(
    question: str,
    checkpoint_id: str = "",
    context: str = "",
    onlychat_url: Optional[str] = None,
    dry_run: bool = False,
) -> Dict[str, Any]:
    """Send (or dry-run) a plover_steno tutor query to only_chat (8899) + aieb."""
    q = (question or "").strip()
    if not q:
        raise ValueError("question must not be empty")

    ep = discover_onlychat_endpoint(onlychat_url)
    status_payload = fetch_onlychat_status(ep) if ep else None
    envelope = build_plover_tutor_query_envelope(
        question=q,
        checkpoint_id=checkpoint_id,
        context=context,
        status_payload=status_payload,
    )
    selected_route = envelope["payload"]["selectedRoute"]
    digest = hashlib.sha256(f"{checkpoint_id}|{q}".encode("utf-8")).hexdigest()[:16]
    item = {
        "id": f"plover-tutor-{digest}",
        "noteId": f"plover-tutor-{checkpoint_id.strip() or 'general'}",
        "appId": PROJECT_ID,
        "title": f"[{PROJECT_ID}:tutor] {q[:80]}",
        "body": (
            f"Checkpoint: {checkpoint_id.strip() or 'general'}\n"
            f"Router: aieb | CostTier: low_cost | Model: {selected_route['selectedModel']}\n\n"
            f"Question:\n{q}\n"
            + (f"\nContext:\n{context.strip()}\n" if context.strip() else "")
        ),
        "source": "plover_steno_tutor",
        "routingProfile": envelope["payload"]["routingProfile"],
        "selectedRoute": selected_route,
        "accountRouterModelSelection": selected_route["selectedModel"],
    }

    if dry_run:
        return {
            "ok": True,
            "dryRun": True,
            "endpoint": ep or ONLYCHAT_DEFAULT_ENDPOINT,
            "envelope": envelope,
            "item": item,
        }

    if not ep:
        return {
            "ok": False,
            "error": "onlychat_endpoint_unreachable",
            "endpoint": ONLYCHAT_DEFAULT_ENDPOINT,
            "envelope": envelope,
        }

    oc_tok = (os.environ.get("ONLY_CHAT_FORAI_TOKEN") or "").strip() or discover_onlychat_token()
    if not oc_tok:
        return {
            "ok": False,
            "error": "onlychat_token_missing",
            "endpoint": ep,
            "envelope": envelope,
        }

    receipt = post_to_onlychat(ep, oc_tok, [item])
    return {
        "ok": True,
        "dryRun": False,
        "endpoint": ep,
        "selectedRoute": selected_route,
        "receipt": receipt,
    }


def default_workspace_dir() -> Path:
    env_dir = os.environ.get("PLOVER_STENO_SYNC_DIR", "").strip()
    if env_dir:
        return Path(env_dir).expanduser().resolve()
    return (Path.home() / ".for_ai_handoffs" / PROJECT_ID).resolve()


def _state_path(out_dir: Path) -> Path:
    return out_dir / "plover_steno_sync_state.json"


def _updates_json_path(out_dir: Path) -> Path:
    return out_dir / "windows_updates.json"


def _updates_md_path(out_dir: Path) -> Path:
    return out_dir / "windows_updates.md"


def _outbox_json_path(out_dir: Path) -> Path:
    return out_dir / "mac_outbox.json"


def load_sync_state(path: Path) -> Dict[str, Any]:
    if path.exists():
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                data.setdefault("pulledHandoffs", {})
                data.setdefault("pushedHandoffs", [])
                data.setdefault("notes", {})
                return data
        except Exception:
            pass
    return {
        "schemaVersion": 1,
        "project": PROJECT_ID,
        "pulledHandoffs": {},
        "pushedHandoffs": [],
        "notes": {},
    }


def save_sync_state(path: Path, state: Dict[str, Any]) -> None:
    _atomic_write_json(path, state)


def is_plover_note(note: Dict[str, Any]) -> bool:
    title = str(note.get("title") or "")
    body = str(note.get("body") or "")
    if _match_app_id_text(f"{title}\n{body}") == PROJECT_ID:
        return True
    lower = f"{title}\n{body}".lower()
    return "plover_steno" in lower or "속기 키보드" in lower


def is_plover_handoff(handoff: Dict[str, Any]) -> bool:
    proj = str(handoff.get("project") or "").strip().lower()
    if proj == PROJECT_ID:
        return True
    title = str(handoff.get("title") or "")
    instr = str(handoff.get("instructions") or "")
    return _match_app_id_text(f"{title}\n{instr}") == PROJECT_ID


def _render_updates_markdown(snapshot: Dict[str, Any]) -> str:
    lines: List[str] = [
        f"# {PROJECT_ID} Windows <-> Mac Sync Snapshot",
        "",
        f"- **Fetched At**: {snapshot.get('fetchedAt', '-')}",
        f"- **Platform**: {snapshot.get('platform', '-')}",
        f"- **Notes Revision**: {snapshot.get('revision', 0)}",
        f"- **Handoffs**: {len(snapshot.get('handoffs') or [])}",
        f"- **Matched Notes**: {len(snapshot.get('notes') or [])}",
        "",
        "## Windows -> Mac Handoffs",
        "",
    ]
    handoffs = snapshot.get("handoffs") or []
    if not handoffs:
        lines.append("- (없음)")
    else:
        for h in handoffs:
            lines.append(
                f"### [{h.get('id')}] {h.get('title') or '(제목 없음)'} "
                f"(`{h.get('sourcePlatform') or '?'} -> {h.get('targetPlatform') or '?'}`, status=`{h.get('status')}`)"
            )
            if h.get("updatedAt"):
                lines.append(f"- Updated: {h['updatedAt']}")
            atts = h.get("downloadedFiles") or []
            if atts:
                lines.append("- Downloaded Files:")
                for fp in atts:
                    lines.append(f"  - `{fp}`")
            instr = str(h.get("instructions") or "").strip()
            if instr:
                lines.append("")
                lines.append(instr[:2000])
            lines.append("")

    lines.append("## Related Blue Cloud Notes")
    lines.append("")
    notes = snapshot.get("notes") or []
    if not notes:
        lines.append("- (없음)")
    else:
        for n in notes:
            lines.append(f"### [{n.get('id')}] {n.get('title') or '(제목 없음)'}")
            if n.get("updatedAt"):
                lines.append(f"- Updated: {n['updatedAt']}")
            preview = str(n.get("bodyPreview") or "").strip()
            if preview:
                lines.append("")
                lines.append(preview)
            lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def _package_attachment_path(raw_path: str, staging_dir: Path) -> Tuple[Path, Optional[str]]:
    """
    If `raw_path` is a directory, zip it deterministically into `staging_dir`
    and return `(zip_path, note)`. Otherwise return `(file_path, None)`.
    """
    src = Path(raw_path).expanduser().resolve()
    if not src.exists():
        raise FileNotFoundError(f"첨부 경로를 찾을 수 없습니다: {src}")
    if src.is_file():
        return src, None
    if src.is_dir():
        staging_dir.mkdir(parents=True, exist_ok=True)
        zip_path = staging_dir / f"{src.name}.zip"
        with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            for item in sorted(src.rglob("*")):
                if item.is_file():
                    rel = item.relative_to(src)
                    # Skip common transient build/cache dirs
                    if any(part in (".git", "__pycache__", ".dart_tool", "build", "node_modules") for part in rel.parts):
                        continue
                    zf.write(item, arcname=str(Path(src.name) / rel))
        return zip_path, f"directory_archive:{src.name}.zip"
    raise ValueError(f"지원하지 않는 첨부 형식입니다: {src}")


def cmd_pull(args: argparse.Namespace) -> int:
    plat = current_platform()
    out_dir = Path(args.out).expanduser().resolve() if args.out else default_workspace_dir()
    out_dir.mkdir(parents=True, exist_ok=True)
    state_file = _state_path(out_dir)
    state = load_sync_state(state_file)

    active_retry_ms = _active_rate_limit_retry_at_ms(state=state)
    if active_retry_ms is not None:
        payload = {
            "ok": True,
            "status": "rate_limit_backoff",
            "skippedBlueCloud": True,
            "project": PROJECT_ID,
            "platform": plat,
            "retryAt": active_retry_ms,
            "retryAtKST": _format_kst_iso(active_retry_ms),
            "outDir": str(out_dir),
        }
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return 0

    try:
        token = discover_bluecloud_token()
    except Exception as exc:
        payload = {
            "ok": False,
            "status": "no_token",
            "project": PROJECT_ID,
            "platform": plat,
            "message": str(exc),
        }
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return 1

    try:
        notes_resp = api_request("GET", "/api/user/notes-sync", token)
        qs = urllib.parse.urlencode({"project": PROJECT_ID})
        handoffs_resp = api_request("GET", f"/api/for-ai/handoffs?{qs}", token)
    except RuntimeError as exc:
        if "HTTP 429" in str(exc):
            backoff_ms = int(time.time() * 1000) + 15 * 60 * 1000
            state["blueCloudBackoffUntilMs"] = backoff_ms
            save_sync_state(state_file, state)
            payload = {
                "ok": True,
                "status": "rate_limit_backoff",
                "skippedBlueCloud": False,
                "project": PROJECT_ID,
                "platform": plat,
                "retryAt": backoff_ms,
                "retryAtKST": _format_kst_iso(backoff_ms),
                "message": str(exc),
            }
            print(json.dumps(payload, ensure_ascii=False, indent=2))
            return 0
        raise

    if "blueCloudBackoffUntilMs" in state:
        state.pop("blueCloudBackoffUntilMs", None)

    raw_handoffs = handoffs_resp.get("handoffs") or []
    pulled_handoffs: List[Dict[str, Any]] = []
    newly_pulled_ids: List[str] = []
    handoff_root = out_dir / "handoffs"

    for h in raw_handoffs:
        if not is_plover_handoff(h):
            continue
        hid = str(h.get("id") or "").strip()
        if not hid:
            continue
        src_plat = str(h.get("sourcePlatform") or "").strip().lower()
        tgt_plat = str(h.get("targetPlatform") or "any").strip().lower()
        if not args.all_targets and tgt_plat not in (plat, "any"):
            continue
        if getattr(args, "windows_only", False) and src_plat != "windows":
            continue
        if getattr(args, "mac_only", False) and src_plat != "mac":
            continue

        downloaded_files: List[str] = []
        if not args.skip_download:
            att_dir = handoff_root / hid
            for att in h.get("attachments") or []:
                local_path = download_attachment(token, att, att_dir)
                downloaded_files.append(str(local_path))

        entry = {
            "id": hid,
            "title": h.get("title"),
            "project": h.get("project") or PROJECT_ID,
            "sourcePlatform": src_plat or "unknown",
            "targetPlatform": tgt_plat,
            "status": h.get("status") or "pending",
            "instructions": h.get("instructions") or "",
            "attachments": h.get("attachments") or [],
            "downloadedFiles": downloaded_files,
            "updatedAt": h.get("updatedAt"),
        }
        pulled_handoffs.append(entry)
        prev = state["pulledHandoffs"].get(hid)
        if not prev or prev.get("updatedAt") != entry["updatedAt"]:
            newly_pulled_ids.append(hid)
        state["pulledHandoffs"][hid] = {
            "title": entry["title"],
            "status": entry["status"],
            "sourcePlatform": entry["sourcePlatform"],
            "updatedAt": entry["updatedAt"],
            "pulledAt": time_now_iso(),
            "downloadedFiles": downloaded_files,
        }

    matched_notes: List[Dict[str, Any]] = []
    for n in notes_resp.get("notes") or []:
        if not is_plover_note(n):
            continue
        nid = str(n.get("id") or "").strip()
        body = str(n.get("body") or "")
        body_hash = hashlib.sha256(body.encode("utf-8")).hexdigest()
        matched_notes.append(
            {
                "id": nid,
                "title": n.get("title") or "",
                "updatedAt": n.get("updatedAt"),
                "bodyHash": body_hash,
                "bodyLength": len(body),
                "bodyPreview": body[:800],
            }
        )
        state["notes"][nid] = {
            "title": n.get("title") or "",
            "bodyHash": body_hash,
            "updatedAt": n.get("updatedAt"),
            "syncedAt": time_now_iso(),
        }

    onlychat_receipt: Optional[Dict[str, Any]] = None
    if args.forward_onlychat and newly_pulled_ids:
        ep = discover_onlychat_endpoint(args.onlychat_url)
        oc_tok = (os.environ.get("ONLY_CHAT_FORAI_TOKEN") or "").strip() or discover_onlychat_token()
        if ep and oc_tok:
            oc_items = []
            for h in pulled_handoffs:
                if h["id"] in newly_pulled_ids:
                    oc_items.append(
                        {
                            "id": f"plover-hof-{h['id']}",
                            "noteId": h["id"],
                            "appId": PROJECT_ID,
                            "title": f"[{PROJECT_ID}] {h['title'] or 'Windows Update'}",
                            "body": (
                                f"Source: {h['sourcePlatform']} -> {h['targetPlatform']}\n"
                                f"Downloaded: {', '.join(h['downloadedFiles']) or '(none)'}\n\n"
                                f"{h['instructions']}"
                            ),
                            "source": "plover_steno_sync",
                            "routingProfile": get_plover_tutor_routing_profile(),
                        }
                    )
            if oc_items:
                try:
                    onlychat_receipt = post_to_onlychat(ep, oc_tok, oc_items)
                except Exception as exc:
                    onlychat_receipt = {"ok": False, "error": str(exc)}

    snapshot = {
        "schemaVersion": 1,
        "project": PROJECT_ID,
        "platform": plat,
        "fetchedAt": time_now_iso(),
        "revision": notes_resp.get("revision") or 0,
        "handoffs": pulled_handoffs,
        "notes": matched_notes,
        "newlyPulledIds": newly_pulled_ids,
    }
    _atomic_write_json(_updates_json_path(out_dir), snapshot)
    _updates_md_path(out_dir).write_text(_render_updates_markdown(snapshot), encoding="utf-8")
    state["lastPullAt"] = snapshot["fetchedAt"]
    save_sync_state(state_file, state)

    result = {
        "ok": True,
        "status": "ok",
        "project": PROJECT_ID,
        "platform": plat,
        "outDir": str(out_dir),
        "handoffCount": len(pulled_handoffs),
        "newlyPulledCount": len(newly_pulled_ids),
        "noteCount": len(matched_notes),
        "onlyChatForwarded": onlychat_receipt,
        "updatesJson": str(_updates_json_path(out_dir)),
        "updatesMarkdown": str(_updates_md_path(out_dir)),
    }
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0


def cmd_inspect(args: argparse.Namespace) -> int:
    out_dir = Path(args.out).expanduser().resolve() if args.out else default_workspace_dir()
    updates_path = _updates_json_path(out_dir)
    state = load_sync_state(_state_path(out_dir))

    if updates_path.exists():
        snapshot = json.loads(updates_path.read_text(encoding="utf-8"))
    else:
        snapshot = {
            "schemaVersion": 1,
            "project": PROJECT_ID,
            "fetchedAt": None,
            "revision": 0,
            "handoffs": [],
            "notes": [],
        }

    if args.json:
        print(
            json.dumps(
                {
                    "ok": True,
                    "outDir": str(out_dir),
                    "snapshot": snapshot,
                    "pushedCount": len(state.get("pushedHandoffs") or []),
                },
                ensure_ascii=False,
                indent=2,
            )
        )
        return 0

    print(f"[{PROJECT_ID}] Local Sync Inbox: {out_dir}")
    print(f"Last Pull: {snapshot.get('fetchedAt') or 'never'} (revision={snapshot.get('revision', 0)})")
    handoffs = snapshot.get("handoffs") or []
    print(f"Handoffs ({len(handoffs)}):")
    for h in handoffs:
        files_n = len(h.get("downloadedFiles") or [])
        print(
            f"  - [{h.get('id')}] {h.get('title')!r} "
            f"({h.get('sourcePlatform')} -> {h.get('targetPlatform')}, status={h.get('status')}, files={files_n})"
        )
    notes = snapshot.get("notes") or []
    print(f"Matched Notes ({len(notes)}):")
    for n in notes:
        print(f"  - [{n.get('id')}] {n.get('title')!r} ({n.get('bodyLength', 0)} chars)")
    return 0


def _emit_rate_limit_backoff(
    plat: str,
    out_dir: Path,
    retry_at_ms: int,
    *,
    skipped: bool,
    message: Optional[str] = None,
) -> int:
    payload: Dict[str, Any] = {
        "ok": True,
        "status": "rate_limit_backoff",
        "skippedBlueCloud": skipped,
        "project": PROJECT_ID,
        "platform": plat,
        "retryAt": retry_at_ms,
        "retryAtKST": _format_kst_iso(retry_at_ms),
        "outDir": str(out_dir),
    }
    if message:
        payload["message"] = message
    print(json.dumps(payload, ensure_ascii=False, indent=2))
    return 0


def cmd_push(args: argparse.Namespace) -> int:
    plat = current_platform()
    out_dir = Path(args.out).expanduser().resolve() if args.out else default_workspace_dir()
    out_dir.mkdir(parents=True, exist_ok=True)
    state_file = _state_path(out_dir)
    state = load_sync_state(state_file)

    active_retry_ms = _active_rate_limit_retry_at_ms(state=state)
    if active_retry_ms is not None:
        return _emit_rate_limit_backoff(plat, out_dir, active_retry_ms, skipped=True)

    instructions = args.instructions or ""
    if args.instructions_file:
        instructions = Path(args.instructions_file).expanduser().resolve().read_text(encoding="utf-8")

    try:
        token = discover_bluecloud_token()
    except Exception as exc:
        print(
            json.dumps(
                {
                    "ok": False,
                    "status": "no_token",
                    "project": PROJECT_ID,
                    "platform": plat,
                    "message": str(exc),
                },
                ensure_ascii=False,
                indent=2,
            )
        )
        return 1

    attachments: List[Dict[str, Any]] = []
    packaged_notes: List[str] = []
    try:
        with tempfile.TemporaryDirectory(prefix="plover_steno_push_") as tmp_dir:
            staging = Path(tmp_dir)
            for raw_att in args.attach or []:
                pkg_path, pkg_note = _package_attachment_path(raw_att, staging)
                if pkg_note:
                    packaged_notes.append(pkg_note)
                attachments.append(upload_attachment(token, str(pkg_path), args.storage))

        payload: Dict[str, Any] = {
            "title": args.title,
            "instructions": instructions,
            "project": PROJECT_ID,
            "sourceDevice": socket.gethostname(),
            "sourcePlatform": plat,
            "targetPlatform": args.to,
            "attachments": attachments,
        }
        if args.note_id:
            payload["noteId"] = args.note_id

        resp = api_request("POST", "/api/for-ai/handoffs", token, payload=payload)
    except RuntimeError as exc:
        if "HTTP 429" in str(exc):
            backoff_ms = int(time.time() * 1000) + 15 * 60 * 1000
            state["blueCloudBackoffUntilMs"] = backoff_ms
            save_sync_state(state_file, state)
            return _emit_rate_limit_backoff(
                plat, out_dir, backoff_ms, skipped=False, message=str(exc)
            )
        raise

    if "blueCloudBackoffUntilMs" in state:
        state.pop("blueCloudBackoffUntilMs", None)

    handoff = resp.get("handoff") or {}

    completed_resp: Optional[Dict[str, Any]] = None
    if args.complete_handoff:
        comp_payload: Dict[str, Any] = {
            "status": "completed",
            "resultSummary": args.complete_summary or f"Synced back via {handoff.get('id', 'mac_push')}",
        }
        completed_resp = api_request(
            "PATCH", f"/api/for-ai/handoffs/{args.complete_handoff}", token, payload=comp_payload
        )
        if args.complete_handoff in state["pulledHandoffs"]:
            state["pulledHandoffs"][args.complete_handoff]["status"] = "completed"

    mailbox_out = notify_agent_mailbox(handoff) if args.notify_mailbox else None

    push_record = {
        "id": handoff.get("id"),
        "title": args.title,
        "sourcePlatform": plat,
        "targetPlatform": args.to,
        "attachmentCount": len(attachments),
        "packagedArchives": packaged_notes,
        "pushedAt": time_now_iso(),
    }
    state["pushedHandoffs"].append(push_record)
    state["pushedHandoffs"] = state["pushedHandoffs"][-100:]
    state["lastPushAt"] = push_record["pushedAt"]
    save_sync_state(state_file, state)
    _atomic_write_json(_outbox_json_path(out_dir), {"lastPush": push_record, "history": state["pushedHandoffs"]})

    print(
        json.dumps(
            {
                "ok": True,
                "project": PROJECT_ID,
                "handoff": handoff,
                "completedSourceHandoff": completed_resp,
                "mailbox": mailbox_out,
                "packagedArchives": packaged_notes,
            },
            ensure_ascii=False,
            indent=2,
        )
    )
    return 0


def _safe_rel_path(raw_name: str) -> Path:
    """Validate an archive/attachment relative path and reject traversal."""
    normalized = raw_name.replace("\\", "/").lstrip("/")
    if not normalized:
        raise ValueError("Empty path in handoff attachment")
    rel = Path(normalized)
    if rel.is_absolute() or any(part in ("..", "") for part in rel.parts):
        raise ValueError(f"Unsafe path traversal detected in attachment: {raw_name!r}")
    return rel


def _strip_single_root_dir(names: List[str]) -> Optional[str]:
    """If all non-empty archive entries share one top-level directory, return it."""
    roots = set()
    for name in names:
        clean = name.replace("\\", "/").strip("/")
        if not clean:
            continue
        parts = clean.split("/")
        if len(parts) < 2:
            return None
        roots.add(parts[0])
        if len(roots) > 1:
            return None
    return next(iter(roots)) if len(roots) == 1 else None


def _backup_existing_file(dest: Path, backup_root: Path, rel_path: Path) -> Optional[str]:
    if not dest.exists() or not dest.is_file():
        return None
    backup_dest = (backup_root / rel_path).resolve()
    if not backup_dest.is_relative_to(backup_root.resolve()):
        raise ValueError(f"Unsafe backup path: {backup_dest}")
    backup_dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(dest, backup_dest)
    return str(backup_dest)


def _resolve_handoff_for_apply(
    out_dir: Path,
    state: Dict[str, Any],
    handoff_id: Optional[str],
) -> Dict[str, Any]:
    updates_path = _updates_json_path(out_dir)
    handoffs: List[Dict[str, Any]] = []
    if updates_path.exists():
        try:
            snap = json.loads(updates_path.read_text(encoding="utf-8"))
            handoffs = list(snap.get("handoffs") or [])
        except Exception:
            handoffs = []

    if handoff_id:
        for h in handoffs:
            if str(h.get("id") or "") == handoff_id:
                return h
        pulled = (state.get("pulledHandoffs") or {}).get(handoff_id)
        if isinstance(pulled, dict):
            return {"id": handoff_id, **pulled}
        raise FileNotFoundError(f"Handoff ID를 찾을 수 없습니다: {handoff_id}")

    for h in handoffs:
        status = str(h.get("status") or "").lower()
        if status not in ("completed", "applied"):
            return h
    if handoffs:
        return handoffs[0]
    raise FileNotFoundError("적용할 수신된 handoff가 없습니다. 먼저 `pull`을 실행하세요.")


def cmd_apply(args: argparse.Namespace) -> int:
    out_dir = Path(args.out).expanduser().resolve() if args.out else default_workspace_dir()
    target_dir = Path(args.target).expanduser().resolve()
    state_file = _state_path(out_dir)
    state = load_sync_state(state_file)

    handoff = _resolve_handoff_for_apply(out_dir, state, args.handoff_id)
    hid = str(handoff.get("id") or "").strip()
    downloaded_files = [Path(p).expanduser().resolve() for p in (handoff.get("downloadedFiles") or [])]
    if not downloaded_files:
        att_dir = out_dir / "handoffs" / hid
        if att_dir.exists():
            downloaded_files = sorted(p for p in att_dir.iterdir() if p.is_file())

    if not downloaded_files:
        raise FileNotFoundError(f"Handoff {hid}에 다운로드된 파일이 없습니다.")

    if not args.dry_run:
        target_dir.mkdir(parents=True, exist_ok=True)
    backup_root = out_dir / "backups" / hid

    applied_files: List[str] = []
    patch_files: List[str] = []
    backed_up_files: List[str] = []

    for src_file in downloaded_files:
        if not src_file.exists():
            raise FileNotFoundError(f"다운로드된 파일을 찾을 수 없습니다: {src_file}")

        if zipfile.is_zipfile(src_file):
            with zipfile.ZipFile(src_file, "r") as zf:
                file_infos = [zi for zi in zf.infolist() if not zi.is_dir()]
                strip_root = _strip_single_root_dir([zi.filename for zi in file_infos]) if args.strip_root else None
                for zi in file_infos:
                    rel = _safe_rel_path(zi.filename)
                    if strip_root and len(rel.parts) > 1 and rel.parts[0] == strip_root:
                        rel = Path(*rel.parts[1:])
                    if any(part in (".git", "__pycache__", ".dart_tool", "build", "node_modules") for part in rel.parts):
                        continue
                    dest = (target_dir / rel).resolve()
                    if not dest.is_relative_to(target_dir):
                        raise ValueError(f"Unsafe target path outside target_dir: {dest}")
                    if not args.dry_run:
                        if not args.no_backup:
                            bkp = _backup_existing_file(dest, backup_root, rel)
                            if bkp:
                                backed_up_files.append(bkp)
                        dest.parent.mkdir(parents=True, exist_ok=True)
                        with zf.open(zi, "r") as zsrc, open(dest, "wb") as dst_f:
                            shutil.copyfileobj(zsrc, dst_f)
                    applied_files.append(str(dest))
        elif src_file.suffix.lower() in (".diff", ".patch"):
            rel = Path(".plover_handoffs") / hid / src_file.name
            dest = (target_dir / rel).resolve()
            if not dest.is_relative_to(target_dir):
                raise ValueError(f"Unsafe patch destination: {dest}")
            if not args.dry_run:
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src_file, dest)
            patch_files.append(str(dest))
        else:
            rel = _safe_rel_path(src_file.name)
            dest = (target_dir / rel).resolve()
            if not dest.is_relative_to(target_dir):
                raise ValueError(f"Unsafe file destination: {dest}")
            if not args.dry_run:
                if not args.no_backup:
                    bkp = _backup_existing_file(dest, backup_root, rel)
                    if bkp:
                        backed_up_files.append(bkp)
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src_file, dest)
            applied_files.append(str(dest))

    completed_resp: Optional[Dict[str, Any]] = None
    if args.complete and not args.dry_run:
        token = discover_bluecloud_token()
        comp_payload: Dict[str, Any] = {
            "status": "completed",
            "resultSummary": args.complete_summary or f"Applied {len(applied_files)} file(s) on {current_platform()}",
        }
        completed_resp = api_request("PATCH", f"/api/for-ai/handoffs/{hid}", token, payload=comp_payload)

    if not args.dry_run:
        applied_at = time_now_iso()
        if hid in state.get("pulledHandoffs", {}):
            state["pulledHandoffs"][hid]["appliedAt"] = applied_at
            state["pulledHandoffs"][hid]["appliedTo"] = str(target_dir)
            if args.complete:
                state["pulledHandoffs"][hid]["status"] = "completed"
        applied_history = state.setdefault("appliedHandoffs", [])
        applied_history.append(
            {
                "id": hid,
                "targetDir": str(target_dir),
                "appliedCount": len(applied_files),
                "patchCount": len(patch_files),
                "backupCount": len(backed_up_files),
                "completed": bool(args.complete),
                "appliedAt": applied_at,
            }
        )
        state["appliedHandoffs"] = applied_history[-100:]
        state["lastApplyAt"] = applied_at
        save_sync_state(state_file, state)

    print(
        json.dumps(
            {
                "ok": True,
                "project": PROJECT_ID,
                "platform": current_platform(),
                "handoffId": hid,
                "targetDir": str(target_dir),
                "dryRun": bool(args.dry_run),
                "appliedFiles": applied_files,
                "patchFiles": patch_files,
                "backedUpFiles": backed_up_files,
                "completed": completed_resp,
            },
            ensure_ascii=False,
            indent=2,
        )
    )
    return 0


def cmd_status(args: argparse.Namespace) -> int:
    out_dir = Path(args.out).expanduser().resolve() if args.out else default_workspace_dir()
    state = load_sync_state(_state_path(out_dir))
    active_retry_ms = _active_rate_limit_retry_at_ms(state=state)
    payload = {
        "ok": True,
        "project": PROJECT_ID,
        "platform": current_platform(),
        "outDir": str(out_dir),
        "lastPullAt": state.get("lastPullAt"),
        "lastPushAt": state.get("lastPushAt"),
        "pulledHandoffCount": len(state.get("pulledHandoffs") or {}),
        "pushedHandoffCount": len(state.get("pushedHandoffs") or []),
        "trackedNoteCount": len(state.get("notes") or {}),
        "rateLimitBackoffActive": active_retry_ms is not None,
        "retryAt": active_retry_ms,
        "retryAtKST": _format_kst_iso(active_retry_ms) if active_retry_ms else None,
        "hasWindowsSnapshot": _updates_json_path(out_dir).exists(),
    }
    if args.json:
        print(json.dumps(payload, ensure_ascii=False, indent=2))
    else:
        print(
            f"[{PROJECT_ID}] platform={payload['platform']} out={out_dir} "
            f"pulled={payload['pulledHandoffCount']} pushed={payload['pushedHandoffCount']} "
            f"notes={payload['trackedNoteCount']}"
        )
    return 0


def cmd_tutor_spec(args: argparse.Namespace) -> int:
    profile = get_plover_tutor_routing_profile()
    ep = discover_onlychat_endpoint(args.onlychat_url) if getattr(args, "probe", False) else None
    status_payload = fetch_onlychat_status(ep) if ep else None
    selected = select_low_cost_tutor_model(status_payload, profile)
    out = {
        "ok": True,
        "project": PROJECT_ID,
        "routingProfile": profile,
        "onlyChatReachable": bool(status_payload is not None),
        "onlyChatEndpoint": ep or ONLYCHAT_DEFAULT_ENDPOINT,
        "selectedRoute": selected,
    }
    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 0


def cmd_tutor_ask(args: argparse.Namespace) -> int:
    res = send_plover_tutor_query(
        question=args.question,
        checkpoint_id=args.checkpoint or "",
        context=args.context or "",
        onlychat_url=args.onlychat_url,
        dry_run=args.dry_run,
    )
    print(json.dumps(res, ensure_ascii=False, indent=2))
    return 0 if res.get("ok") else 1


PLOVER_ONBOARDING_CHECKPOINTS: List[Dict[str, Any]] = [
    {
        "id": "cp-01-device-setup",
        "order": 1,
        "title": "디바이스 & 입력 프로토콜 셋업",
        "acceptedInputs": ["NKRO", "GEMINI_PR", "GEMINIPR", "TX_BOLT", "TXBOLT", "USB", "READY"],
        "expectedDisplay": "NKRO / GEMINI_PR / TX_BOLT",
    },
    {
        "id": "cp-02-home-position",
        "order": 2,
        "title": "기본 홈 포지션 & 키 배치 익히기",
        "acceptedInputs": ["STPH", "AOEU", "FRPB", "STKPWHR", "HOME"],
        "expectedDisplay": "STPH / AOEU / FRPB",
    },
    {
        "id": "cp-03-checkpoint-map",
        "order": 3,
        "title": "체크포인트 맵(기초 코드 조합) 달성",
        "acceptedInputs": ["ST", "AO", "FRPB", "MAP_OK"],
        "mapTargets": ["ST", "AO", "FRPB"],
        "expectedDisplay": "ST -> AO -> FRPB",
    },
    {
        "id": "cp-04-first-word",
        "order": 4,
        "title": "첫 속기 단어 입력 성공",
        "acceptedInputs": ["HRO", "HELLO", "KAT", "CAT", "STENO", "안녕"],
        "expectedDisplay": "HRO (hello) / KAT (cat)",
    },
]


def _normalize_course_input(raw: str) -> str:
    return "".join(ch for ch in raw.strip().upper() if not ch.isspace() and ch != "-")


def _course_progress_path(out_dir: Path) -> Path:
    return out_dir / "plover_steno_onboarding_progress.json"


def load_onboarding_progress(out_dir: Path) -> Dict[str, Any]:
    path = _course_progress_path(out_dir)
    if path.exists():
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
        except Exception:
            pass
    return {
        "completedCheckpointIds": [],
        "verifiedMapTargets": [],
        "selectedProtocol": "",
        "firstWordInput": "",
        "attemptCount": 0,
        "updatedAtIso": "",
    }


def save_onboarding_progress(out_dir: Path, progress: Dict[str, Any]) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    _atomic_write_json(_course_progress_path(out_dir), progress)


def verify_onboarding_checkpoint(
    progress: Dict[str, Any],
    checkpoint_id: str,
    raw_input: str,
) -> Dict[str, Any]:
    cp = next((c for c in PLOVER_ONBOARDING_CHECKPOINTS if c["id"] == checkpoint_id.strip()), None)
    if cp is None:
        return {
            "ok": False,
            "passed": False,
            "message": f"Unknown checkpoint: {checkpoint_id}",
            "progress": progress,
        }
    completed = list(progress.get("completedCheckpointIds") or [])
    for prior in PLOVER_ONBOARDING_CHECKPOINTS:
        if prior["order"] < cp["order"] and prior["id"] not in completed:
            return {
                "ok": False,
                "passed": False,
                "message": f"Complete prior checkpoint first: {prior['id']}",
                "progress": progress,
                "nextCheckpointId": prior["id"],
            }

    norm = _normalize_course_input(raw_input)
    attempts = int(progress.get("attemptCount") or 0) + 1
    accepted = {_normalize_course_input(x) for x in cp["acceptedInputs"]}
    if not norm or norm not in accepted:
        updated = {**progress, "attemptCount": attempts, "updatedAtIso": time_now_iso()}
        return {
            "ok": False,
            "passed": False,
            "message": f"Input mismatch. Expected: {cp['expectedDisplay']}",
            "progress": updated,
        }

    map_targets = list(progress.get("verifiedMapTargets") or [])
    protocol = str(progress.get("selectedProtocol") or "")
    first_word = str(progress.get("firstWordInput") or "")
    cp_done_now = False

    if cp["id"] == "cp-01-device-setup":
        protocol = norm
        if cp["id"] not in completed:
            completed.append(cp["id"])
        cp_done_now = True
    elif cp["id"] == "cp-03-checkpoint-map":
        targets = list(cp.get("mapTargets") or [])
        if norm == "MAPOK":
            for t in targets:
                if t not in map_targets:
                    map_targets.append(t)
        elif norm not in map_targets:
            map_targets.append(norm)
        if all(t in map_targets for t in targets):
            if cp["id"] not in completed:
                completed.append(cp["id"])
            cp_done_now = True
    elif cp["id"] == "cp-04-first-word":
        first_word = raw_input.strip()
        if cp["id"] not in completed:
            completed.append(cp["id"])
        cp_done_now = True
    else:
        if cp["id"] not in completed:
            completed.append(cp["id"])
        cp_done_now = True

    updated = {
        "completedCheckpointIds": completed,
        "verifiedMapTargets": map_targets,
        "selectedProtocol": protocol,
        "firstWordInput": first_word,
        "attemptCount": attempts,
        "updatedAtIso": time_now_iso(),
    }
    all_done = all(c["id"] in completed for c in PLOVER_ONBOARDING_CHECKPOINTS)
    next_cp = next(
        (c["id"] for c in PLOVER_ONBOARDING_CHECKPOINTS if c["id"] not in completed),
        PLOVER_ONBOARDING_CHECKPOINTS[-1]["id"],
    )
    return {
        "ok": True,
        "passed": True,
        "checkpointCompleted": cp_done_now,
        "courseCompleted": all_done,
        "nextCheckpointId": next_cp,
        "progress": updated,
    }


def cmd_course(args: argparse.Namespace) -> int:
    out_dir = Path(args.out).expanduser() if args.out else default_workspace_dir()
    if args.reset:
        empty = {
            "completedCheckpointIds": [],
            "verifiedMapTargets": [],
            "selectedProtocol": "",
            "firstWordInput": "",
            "attemptCount": 0,
            "updatedAtIso": time_now_iso(),
        }
        save_onboarding_progress(out_dir, empty)
        print(json.dumps({"ok": True, "reset": True, "progress": empty}, ensure_ascii=False, indent=2))
        return 0
    progress = load_onboarding_progress(out_dir)
    if args.verify:
        res = verify_onboarding_checkpoint(progress, args.verify, args.input or "")
        save_onboarding_progress(out_dir, res["progress"])
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("passed") else 1
    all_done = all(
        c["id"] in (progress.get("completedCheckpointIds") or [])
        for c in PLOVER_ONBOARDING_CHECKPOINTS
    )
    print(
        json.dumps(
            {
                "ok": True,
                "project": PROJECT_ID,
                "checkpoints": PLOVER_ONBOARDING_CHECKPOINTS,
                "courseCompleted": all_done,
                "progress": progress,
            },
            ensure_ascii=False,
            indent=2,
        )
    )
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description="Bidirectional Mac <-> Windows sync pipeline for plover_steno"
    )
    sub = p.add_subparsers(dest="cmd", required=True)

    pp = sub.add_parser("pull", help="Receive & inspect Windows plover_steno handoffs and notes")
    pp.add_argument("--out", help="Local sync workspace directory")
    pp.add_argument("--all-targets", action="store_true", help="Include handoffs regardless of targetPlatform")
    pp.add_argument("--windows-only", action="store_true", help="Only include handoffs with sourcePlatform=windows")
    pp.add_argument("--mac-only", action="store_true", help="Only include handoffs with sourcePlatform=mac")
    pp.add_argument("--skip-download", action="store_true", help="Do not download attachment blobs")
    pp.add_argument("--forward-onlychat", action="store_true", help="Forward newly pulled handoffs to OnlyChat")
    pp.add_argument("--onlychat-url", help="Override OnlyChat loopback URL")
    pp.set_defaults(func=cmd_pull)

    ip = sub.add_parser("inspect", help="Inspect cached Windows plover_steno updates offline")
    ip.add_argument("--out", help="Local sync workspace directory")
    ip.add_argument("--json", action="store_true")
    ip.set_defaults(func=cmd_inspect)

    sp = sub.add_parser("push", help="Send Mac-side plover_steno changes/plans back to Windows")
    sp.add_argument("--out", help="Local sync workspace directory")
    sp.add_argument("--to", default="windows", choices=["windows", "mac", "any"])
    sp.add_argument("--title", required=True)
    sp.add_argument("--instructions", default="")
    sp.add_argument("--instructions-file")
    sp.add_argument("--note-id")
    sp.add_argument("--attach", action="append", help="File or directory path to package & attach")
    sp.add_argument("--storage", choices=["auto", "gdrive", "bluecloud_blob"], default="auto")
    sp.add_argument("--notify-mailbox", action="store_true")
    sp.add_argument("--complete-handoff", help="Mark a pulled Windows handoff ID as completed")
    sp.add_argument("--complete-summary", help="Summary when completing --complete-handoff")
    sp.set_defaults(func=cmd_push)

    ap = sub.add_parser("apply", help="Unpack & apply a pulled plover_steno handoff into a target directory")
    ap.add_argument("--out", help="Local sync workspace directory")
    ap.add_argument("--handoff-id", help="Handoff ID to apply (defaults to latest unapplied handoff)")
    ap.add_argument("--target", required=True, help="Target plover_steno directory to apply files into")
    ap.add_argument("--strip-root", dest="strip_root", action="store_true", default=True, help="Strip single root directory from zip archives (default)")
    ap.add_argument("--no-strip-root", dest="strip_root", action="store_false", help="Preserve archive root directory")
    ap.add_argument("--no-backup", action="store_true", help="Do not back up overwritten files")
    ap.add_argument("--dry-run", action="store_true", help="Preview files without modifying target directory")
    ap.add_argument("--complete", action="store_true", help="Mark handoff completed on Blue Cloud after apply")
    ap.add_argument("--complete-summary", help="Summary when completing handoff")
    ap.set_defaults(func=cmd_apply)

    stp = sub.add_parser("status", help="Show plover_steno bidirectional sync status")
    stp.add_argument("--out", help="Local sync workspace directory")
    stp.add_argument("--json", action="store_true")
    stp.set_defaults(func=cmd_status)

    tsp = sub.add_parser("tutor-spec", help="Show low-cost only_chat(8899) + aieb tutor routing profile")
    tsp.add_argument("--probe", action="store_true", help="Probe live OnlyChat /api/status on port 8899")
    tsp.add_argument("--onlychat-url", help="Override OnlyChat loopback URL")
    tsp.set_defaults(func=cmd_tutor_spec)

    tap = sub.add_parser("tutor-ask", help="Send a plover_steno tutor query via only_chat(8899) + aieb")
    tap.add_argument("--question", required=True, help="Beginner tutor question")
    tap.add_argument("--checkpoint", default="", help="Checkpoint ID (e.g., cp-01-setup)")
    tap.add_argument("--context", default="", help="Optional stroke/device context")
    tap.add_argument("--onlychat-url", help="Override OnlyChat loopback URL")
    tap.add_argument("--dry-run", action="store_true", help="Build envelope without posting to OnlyChat")
    tap.set_defaults(func=cmd_tutor_ask)

    cp_parser = sub.add_parser("course", help="Beginner onboarding course & checkpoint verification")
    cp_parser.add_argument("--out", help="Local sync workspace directory")
    cp_parser.add_argument("--verify", help="Checkpoint ID to verify (e.g., cp-01-device-setup)")
    cp_parser.add_argument("--input", default="", help="Stroke or protocol input for verification")
    cp_parser.add_argument("--reset", action="store_true", help="Reset onboarding progress")
    cp_parser.set_defaults(func=cmd_course)

    return p


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    try:
        return args.func(args)
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
