#!/usr/bin/env python3
"""Stdio MCP server for Auto For AI.

Allows any AI agent (Antigravity, Codex, Claude, etc.) to inspect status,
pause/resume Auto For AI, list tasks, sync once, mark completed/failed items,
run health checks, and control OnlyChat tasks without relying on Auto Router.
"""

from __future__ import annotations

import argparse
import io
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from contextlib import redirect_stdout
from pathlib import Path
from typing import Any, Dict, List, Optional

BRIDGE_DIR = Path(__file__).resolve().parent
if str(BRIDGE_DIR) not in sys.path:
    sys.path.insert(0, str(BRIDGE_DIR))

import auto_for_ai_state as state_mod
import for_ai_auto_doctor as doctor_mod
import for_ai_hygiene as hygiene_mod
import for_ai_onlychat_sync as sync_mod
import for_ai_updater as updater_mod

SERVER_INFO = {"name": "auto-for-ai", "version": "1.0.0"}
PROTOCOL_VERSION = "2024-11-05"
_CLIENT_INFO: Dict[str, Any] = {}


def _detect_host_client() -> str:
    """Return 'antigravity' or 'codex' based on MCP clientInfo and environment."""
    if os.environ.get("ANTIGRAVITY_LS_ADDRESS") and os.environ.get("ANTIGRAVITY_CSRF_TOKEN"):
        return "antigravity"
    client_name = str(_CLIENT_INFO.get("name") or "").strip().lower()
    if "codex" in client_name:
        return "codex"
    if any(os.environ.get(k) for k in ("CODEX_THREAD_ID", "CODEX_SANDBOX_NETWORK_DISABLED", "CODEX_CI")):
        return "codex"
    return "antigravity"


def _onlychat_json(
    endpoint: str,
    pathname: str,
    *,
    method: str = "GET",
    token: str = "",
    payload: Optional[Dict[str, Any]] = None,
    timeout: float = 8.0,
) -> Dict[str, Any]:
    url = f"{endpoint.rstrip('/')}{pathname}"
    headers = {"Accept": "application/json", "Origin": endpoint.rstrip("/")}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = None
    if payload is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8", "replace"))


def _detect_agent_runners() -> Dict[str, Any]:
    cli_runners = {
        name: shutil.which(name)
        for name in ("codex", "claude", "dsh", "gemini")
    }
    antigravity_ready = bool(
        os.environ.get("ANTIGRAVITY_LS_ADDRESS")
        and os.environ.get("ANTIGRAVITY_CSRF_TOKEN")
    )
    return {
        "mcp_self": True,
        "antigravity": antigravity_ready,
        **{k: bool(v) for k, v in cli_runners.items()},
        "paths": {k: v for k, v in cli_runners.items() if v},
    }


def _resolve_execution_mode(
    args: Dict[str, Any],
    onlychat_running: bool,
    config: Optional[Dict[str, Any]] = None,
) -> Dict[str, str]:
    cfg = config if config is not None else state_mod.read_auto_for_ai_config()
    override = str(args.get("executionMode") or args.get("mode") or "").strip().lower()
    configured = (
        override
        if override in state_mod.VALID_EXECUTION_MODES
        else str(cfg.get("executionMode") or "agent")
    )
    if configured == "auto":
        # Never auto-bridge to OnlyChat/Omnichat when OnlyChat happens to be running.
        effective = "agent"
    else:
        effective = configured
    return {"configured": configured, "effective": effective}


_CHECKBOX_RE = re.compile(r"^\s*[-*]\s+\[[ xX]\]\s+")
_HEADING_RE = re.compile(r"^\s*#{1,6}\s+")
_HR_RE = re.compile(r"^\s*([-*_─])\1{2,}\s*$")
_BULLET_RE = re.compile(r"^(\s*)(?:[-*+]|\d+[.)])\s+(.+)$")
# Note metadata, Auto FOR AI status footers, and table rows are not tasks.
_NOT_TASK_RE = re.compile(
    r"^(\||\*\*(대상 앱|연관|작성일|상태|출처)\*\*\s*:|\[project:[a-z0-9_-]+\]\s*$|───\s*🤖\s*Auto FOR AI|\[Auto FOR AI 상태\]|상태\s*:\s*[✅⏸️❌🔄⚠️⏳📋📥]|모델/실행\s*:|비고\s*:|마지막\s*업데이트\s*:|처리\s*시각\s*:|─{3,}\s*$)",
    re.IGNORECASE,
)


def _is_deleted_handoff(handoff: Any) -> bool:
    if not isinstance(handoff, dict):
        return True
    return bool(
        handoff.get("deletedAt")
        or handoff.get("deleted") is True
        or handoff.get("isDeleted") is True
        or str(handoff.get("status") or "").strip().lower() == "deleted"
    )


def _matches_project_filter(record: Dict[str, Any], project_filter: str) -> bool:
    raw_pf = str(project_filter or "").strip().lower()
    if not raw_pf:
        return True
    norm_pf = doctor_mod.normalize_project_slug(raw_pf) or raw_pf

    rec_project_raw = str(record.get("project") or "").strip().lower()
    rec_project_norm = doctor_mod.normalize_project_slug(rec_project_raw)
    rec_related: List[str] = []
    for raw_rel in (record.get("relatedProjects") or record.get("relatedApps") or []):
        rel_str = str(raw_rel or "").strip().lower()
        if not rel_str:
            continue
        rel_norm = doctor_mod.normalize_project_slug(rel_str) or rel_str
        if rel_norm not in rec_related:
            rec_related.append(rel_norm)

    if not rec_project_norm and not rec_related and ("body" in record or "instructions" in record):
        meta_proj, meta_rel = doctor_mod.extract_note_project_metadata({
            "title": record.get("title"),
            "body": record.get("body") if "body" in record else record.get("instructions"),
            "project": record.get("project"),
            "relatedProjects": record.get("relatedProjects") or record.get("relatedApps"),
        })
        rec_project_norm = meta_proj
        rec_related = list(meta_rel)

    if rec_project_norm == norm_pf or (rec_project_raw and rec_project_raw == raw_pf):
        return True
    if norm_pf in rec_related or raw_pf in rec_related:
        return True
    if raw_pf in str(record.get("id") or "").lower():
        return True
    if not rec_project_norm:
        title_lower = str(record.get("title") or "").lower()
        if raw_pf in title_lower or (norm_pf != raw_pf and norm_pf in title_lower):
            return True
    return False


def _detect_user_added_inputs(body: str) -> List[Dict[str, Any]]:
    """Detect free-form or unformatted user-added lines in a For AI note body that are not yet checklists."""
    if not body:
        return []
    detected: List[Dict[str, Any]] = []
    in_code_block = False
    in_auto_footer = False
    for idx, raw_line in enumerate(body.splitlines()):
        stripped = raw_line.strip()
        if stripped.startswith("```") or stripped.startswith("~~~"):
            in_code_block = not in_code_block
            continue
        if in_code_block or not stripped:
            continue
        unboxed = re.sub(r"^(?:[-*]\s*\[[ xX]\]\s*)?", "", stripped)
        if unboxed.startswith("─── 🤖 Auto FOR AI"):
            in_auto_footer = True
            continue
        if in_auto_footer:
            if stripped.startswith("─"):
                in_auto_footer = False
            continue
        if unboxed.startswith("[Auto FOR AI 상태]") or re.match(r"^상태\s*:", unboxed):
            continue
        if _CHECKBOX_RE.match(raw_line) or _HEADING_RE.match(raw_line) or _HR_RE.match(raw_line):
            continue
        if stripped.startswith("<!--") or stripped.startswith(">"):
            continue
        m = _BULLET_RE.match(raw_line)
        clean_text = m.group(2).strip() if m else stripped
        if clean_text and not _NOT_TASK_RE.match(clean_text):
            detected.append({
                "line": idx + 1,
                "raw": raw_line,
                "text": clean_text,
            })
    return detected


def _normalize_user_added_inputs(body: str) -> tuple[str, List[Dict[str, Any]]]:
    """Convert detected user-added unformatted lines into `- [ ]` checklist items in-place."""
    if not body:
        return body, []
    detected = _detect_user_added_inputs(body)
    if not detected:
        return body, []
    by_line = {item["line"]: item for item in detected}
    lines = body.splitlines()
    new_lines: List[str] = []
    for idx, raw_line in enumerate(lines):
        item = by_line.get(idx + 1)
        if item is None:
            new_lines.append(raw_line)
        else:
            indent = raw_line[: len(raw_line) - len(raw_line.lstrip())]
            new_lines.append(f"{indent}- [ ] {item['text']}")
    trailing_nl = "\n" if body.endswith("\n") else ""
    return "\n".join(new_lines) + trailing_nl, detected


def _is_actionable_mac_item(text: str) -> bool:
    """Return True if a pendingMacItem is genuinely unattempted/actionable on Mac."""
    s = str(text or "").strip()
    if not s or s == "[ ]":
        return False
    unboxed = re.sub(r"^(?:(?:[-*]|\d+[.)])\s+)?(?:\[[ xX]\]\s*)?", "", s).strip()
    if not unboxed:
        return False
    if (
        unboxed.startswith("───")
        or unboxed.startswith("[Auto FOR AI 상태]")
        or re.match(r"^(?:상태|모델/실행|비고|마지막\s*업데이트|처리\s*시각)\s*:", unboxed)
    ):
        return False
    if "[실패:" in unboxed or "[Mac 건너뜀" in unboxed or "[완료" in unboxed:
        return False
    return True


def _collect_agent_tasks(
    *,
    project_filter: str = "",
    note_id: str = "",
    limit: int = 5,
    include_body: bool = True,
) -> Dict[str, Any]:
    ledger = doctor_mod.sync_task_ledger()
    raw_notes = [n for n in (ledger.get("notes") or []) if not doctor_mod.is_note_deleted(n)]
    raw_handoffs = [h for h in (ledger.get("handoffs") or []) if not _is_deleted_handoff(h)]

    if note_id:
        raw_notes = [n for n in raw_notes if str(n.get("id") or "") == note_id]
    elif project_filter:
        raw_notes = [n for n in raw_notes if _matches_project_filter(n, project_filter)]
        raw_handoffs = [h for h in raw_handoffs if _matches_project_filter(h, project_filter)]

    # Fetch bodies up front when requested so we can detect user-added unformatted inputs too.
    body_by_id: Dict[str, str] = {}
    if include_body and raw_notes:
        try:
            token = sync_mod.discover_bluecloud_token()
            if token:
                notes_resp = sync_mod.api_request("GET", "/api/user/notes-sync", token)
                deleted_map = doctor_mod.build_deleted_note_map(notes_resp.get("deletedIds") or [])
                for n in notes_resp.get("notes") or []:
                    if doctor_mod.is_note_deleted(n, deleted_map):
                        continue
                    nid = str(n.get("id") or "")
                    if nid:
                        body_by_id[nid] = str(n.get("body") or "")
        except Exception:
            pass

    unstructured_by_id: Dict[str, List[Dict[str, Any]]] = {
        str(n.get("id") or ""): _detect_user_added_inputs(body_by_id.get(str(n.get("id") or ""), ""))
        for n in raw_notes
    }

    # Prioritize notes that actually have actionable (unfailed) Mac items or user-added unformatted inputs; skip windows-only notes on Mac.
    actionable_by_id: Dict[str, List[str]] = {
        str(n.get("id") or ""): [
            item for item in (n.get("pendingMacItems") or [])
            if _is_actionable_mac_item(item)
        ]
        for n in raw_notes
    }
    actionable_notes = []
    for n in raw_notes:
        nid = str(n.get("id") or "")
        mac_items = list(n.get("pendingMacItems") or [])
        act_items = actionable_by_id.get(nid) or []
        unstruct = unstructured_by_id.get(nid) or []
        if note_id:
            actionable_notes.append(n)
        elif act_items or unstruct:
            actionable_notes.append(n)
        elif (
            not mac_items
            and str(n.get("status") or "").lower() == "pending"
            and str(n.get("dualOsStatus") or "").lower() != "windows_todo"
        ):
            actionable_notes.append(n)
    actionable_notes.sort(
        key=lambda n: (
            0 if n.get("priorityFlag") else 1,
            0 if n.get("urgent") else 1,
            -len(actionable_by_id.get(str(n.get("id") or "")) or []),
            -len(unstructured_by_id.get(str(n.get("id") or "")) or []),
            str(n.get("updatedAt") or ""),
        )
    )
    selected_notes = actionable_notes[:limit]

    tasks: List[Dict[str, Any]] = []
    for n in selected_notes:
        nid = str(n.get("id") or "")
        mac_items = list(n.get("pendingMacItems") or [])
        act_items = actionable_by_id.get(nid) or []
        body = body_by_id.get(nid, "")
        unstructured = unstructured_by_id.get(nid, [])
        tasks.append({
            "noteId": nid,
            "title": str(n.get("title") or ""),
            "project": n.get("project"),
            "relatedProjects": list(n.get("relatedProjects") or []),
            "status": n.get("status"),
            "urgent": bool(n.get("urgent")),
            "priorityFlag": bool(n.get("priorityFlag")),
            "dualOsStatus": n.get("dualOsStatus"),
            "pendingMacCount": len(mac_items),
            "pendingMacItems": mac_items,
            "actionableMacCount": len(act_items),
            "actionableMacItems": act_items,
            "unstructuredCount": len(unstructured),
            "unstructuredInputs": unstructured,
            "body": body[:12000] if body else None,
            "updatedAt": n.get("updatedAt"),
        })

    pending_handoffs = [
        h for h in raw_handoffs
        if str(h.get("status") or "").lower() in ("pending", "dispatched", "")
    ][:limit]

    return {
        "counts": ledger.get("counts") or {},
        "tasks": tasks,
        "handoffs": pending_handoffs,
    }


def _build_agent_prompt(task: Dict[str, Any], *, single_slice: bool = True) -> str:
    note_id = str(task.get("noteId") or "")
    title = str(task.get("title") or "For AI Task")
    project = str(task.get("project") or "auto")
    raw_items = task.get("actionableMacItems")
    if raw_items is None:
        items = [x for x in (task.get("pendingMacItems") or []) if _is_actionable_mac_item(x)]
    else:
        items = list(raw_items)
    total_actionable = len(items)
    selected_items = items[:1] if (single_slice and items) else items
    body = str(task.get("body") or "").strip()
    lines = [
        "[Auto For AI · AI Agent Direct Task]",
        f"noteId: {note_id}",
        f"title: {title}",
        f"project: {project}",
        f"sliceMode: {'single_slice (1 item per session)' if single_slice else 'full_note'} (actionable remaining: {total_actionable})",
        "",
        "Target checklist item(s) for THIS session:",
    ]
    for idx, item in enumerate(selected_items, 1):
        lines.append(f"{idx}. [ ] {item}")
    if body:
        lines.extend(["", "Note body (context only — do NOT execute other items or already-failed items):", body[:6000]])
    lines.extend([
        "",
        "SOP Instructions:",
        "1. Execute ONLY the target checklist item(s) listed above in this session.",
        "2. If blocked on Mac (e.g., missing repo, disconnected iPhone/Watch, missing live OAuth/credentials), do NOT hang or retry; immediately record the blocker via auto_for_ai_mark_item(noteId, matchText, status='failed', detail='[Mac 건너뜀 YYYY-MM-DD] <reason>') and end cleanly.",
        "3. Otherwise implement, verify with focused unit tests/checks, and call auto_for_ai_mark_item(noteId, matchText, status='completed', detail='<verified summary>').",
        "4. Do NOT process other items or spawn Antigravity chats; exit cleanly once this single slice is marked.",
    ])
    return "\n".join(lines)


def _create_antigravity_conversation(
    prompt: str,
    *,
    title: str = "",
    model: str = "flash",
    tags: Optional[List[str]] = None,
    timeout: int = 15,
) -> Dict[str, Any]:
    addr = str(os.environ.get("ANTIGRAVITY_LS_ADDRESS") or "").strip()
    csrf = str(os.environ.get("ANTIGRAVITY_CSRF_TOKEN") or "").strip()
    if not addr or not csrf:
        raise RuntimeError(
            "Antigravity ConversationService env vars (ANTIGRAVITY_LS_ADDRESS, ANTIGRAVITY_CSRF_TOKEN) are not set."
        )
    payload: Dict[str, Any] = {
        "model": model or "flash",
        "tags": list(tags or ["auto-for-ai"]),
        "prompt": [{"text": prompt}],
    }
    if title:
        payload["title"] = title
    project_id = str(os.environ.get("ANTIGRAVITY_PROJECT_ID") or "").strip()
    if project_id:
        payload["projectId"] = project_id

    req = urllib.request.Request(
        f"http://{addr}/product.v1.ConversationService/CreateConversation",
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "Connect-Protocol-Version": "1",
            "x-antigravity-csrf-token": csrf,
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        res = json.loads(resp.read().decode("utf-8", "replace"))
    conv = res.get("conversation") if isinstance(res, dict) else {}
    if not isinstance(conv, dict):
        conv = {}
    return {
        "ok": True,
        "runner": "antigravity",
        "newChat": True,
        "conversationId": conv.get("conversationId") or conv.get("id") or "",
        "title": title or conv.get("title") or "",
        "model": model or "flash",
    }


def _run_headless_agent(
    runner: str,
    prompt: str,
    *,
    cwd: Optional[str] = None,
    timeout: int = 300,
    title: str = "",
    model: str = "flash",
    effort: str = "medium",
) -> Dict[str, Any]:
    detected = _detect_agent_runners()
    chosen = runner
    if chosen == "auto":
        for cand in ("antigravity", "codex", "claude", "dsh", "gemini"):
            if detected.get(cand):
                chosen = cand
                break
        else:
            raise RuntimeError(
                "No new-chat AI agent runner (antigravity, codex, claude, dsh, gemini) available."
            )
    elif not detected.get(chosen):
        raise RuntimeError(f"Requested AI agent runner '{chosen}' is not available.")

    if chosen == "antigravity":
        return _create_antigravity_conversation(prompt, title=title, model=model)

    if chosen == "codex":
        codex_bin = (detected.get("paths") or {}).get("codex") or "codex"
        cmd = [codex_bin, "exec", "-s", "danger-full-access", "--skip-git-repo-check"]
        if model and model not in ("auto", "flash"):
            cmd.extend(["-m", model])
        if effort in ("low", "medium", "high", "xhigh", "max"):
            cmd.extend(["-c", f'model_reasoning_effort="{effort}"'])
        cmd.extend(["--", prompt])
    elif chosen == "claude":
        cmd = ["claude", "-p", prompt]
    elif chosen == "dsh":
        cmd = ["dsh", "--profile", "headless", prompt]
    elif chosen == "gemini":
        cmd = ["gemini", "-p", prompt]
    else:
        raise ValueError(f"Unsupported headless runner: {chosen}")

    proc = subprocess.run(
        cmd,
        cwd=cwd or str(Path.home()),
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    return {
        "ok": proc.returncode == 0,
        "runner": chosen,
        "model": model,
        "effort": effort,
        "newChat": True,
        "exitCode": proc.returncode,
        "stdout": (proc.stdout or "")[-4000:],
        "stderr": (proc.stderr or "")[-2000:],
    }


def tool_auto_for_ai_status(args: Dict[str, Any]) -> Dict[str, Any]:
    onlychat_url = (args.get("onlychatUrl") or "").strip() or None
    endpoint = sync_mod.discover_onlychat_endpoint(onlychat_url)
    pause_state = state_mod.read_auto_for_ai_state()
    config = state_mod.read_auto_for_ai_config()
    disk = doctor_mod.check_storage_guard()

    onlychat_status: Optional[Dict[str, Any]] = None
    if endpoint:
        try:
            onlychat_status = _onlychat_json(endpoint, "/api/forai-feedback/status", timeout=4.0)
        except Exception as exc:
            onlychat_status = {"ok": False, "error": str(exc)}

    ledger_counts: Dict[str, int] = {}
    ledger_path = doctor_mod.DEFAULT_LEDGER_PATH
    if ledger_path.exists():
        try:
            ledger_data = json.loads(ledger_path.read_text(encoding="utf-8"))
            ledger_counts = dict(ledger_data.get("counts") or {})
        except Exception:
            ledger_counts = {}

    onlychat_running = endpoint is not None
    paused = bool(pause_state.get("paused"))
    mode_info = _resolve_execution_mode(args, onlychat_running, config=config)
    effective_mode = mode_info["effective"]
    onlychat_required = effective_mode == "onlychat"
    can_run = (not paused) and (onlychat_running or not onlychat_required)
    if paused:
        waiting_reason: Optional[str] = "auto_for_ai_paused"
    elif onlychat_required and not onlychat_running:
        waiting_reason = "onlychat_not_running"
    else:
        waiting_reason = None

    update_status = None
    if os.environ.get("FOR_AI_NO_UPDATE_CHECK") != "1":
        try:
            update_status = updater_mod.read_cached_update_status()
        except Exception:
            update_status = None

    return {
        "ok": True,
        "executionMode": mode_info["configured"],
        "effectiveMode": effective_mode,
        "onlyChatRequired": onlychat_required,
        "agentRunner": config.get("agentRunner", "auto"),
        "availableAgentRunners": _detect_agent_runners(),
        "onlyChatRunning": onlychat_running,
        "onlyChatEndpoint": endpoint,
        "onlyChatPaused": bool(pause_state.get("onlychatPaused", True)),
        "onlyChatBridgingDisabled": effective_mode != "onlychat",
        "paused": paused,
        "canRun": can_run,
        "pauseState": pause_state,
        "disk": disk,
        "ledgerCounts": ledger_counts,
        "onlyChatStatus": onlychat_status,
        "waitingReason": waiting_reason,
        "updateStatus": update_status,
    }


def tool_auto_for_ai_check_update(args: Dict[str, Any]) -> Dict[str, Any]:
    remote = str(args.get("remote") or "origin").strip() or "origin"
    branch = str(args.get("branch") or "").strip()
    return updater_mod.check_for_updates(remote=remote, branch=branch, fetch=True)


def tool_auto_for_ai_apply_update(args: Dict[str, Any]) -> Dict[str, Any]:
    remote = str(args.get("remote") or "origin").strip() or "origin"
    branch = str(args.get("branch") or "").strip()
    force = bool(args.get("force", False))
    return updater_mod.apply_update(remote=remote, branch=branch, force=force)


def tool_auto_for_ai_pause(args: Dict[str, Any]) -> Dict[str, Any]:
    reason = str(args.get("reason") or "AI 에이전트/사용자 일시중지 요청").strip()
    actor = str(args.get("actor") or "mcp_agent").strip()
    updated = state_mod.set_auto_for_ai_paused(True, reason=reason, actor=actor)
    return {
        "ok": True,
        "paused": True,
        "pauseState": updated,
        "message": "Auto For AI가 일시중지되었습니다. 앱의 재개(Resume) 아이콘 또는 auto_for_ai_resume 전까지 유지됩니다.",
    }


def tool_auto_for_ai_resume(args: Dict[str, Any]) -> Dict[str, Any]:
    actor = str(args.get("actor") or "mcp_agent").strip()
    updated = state_mod.set_auto_for_ai_paused(False, actor=actor)
    endpoint = sync_mod.discover_onlychat_endpoint()
    onlychat_running = endpoint is not None
    config = state_mod.read_auto_for_ai_config()
    mode_info = _resolve_execution_mode(args, onlychat_running, config=config)
    effective_mode = mode_info["effective"]
    onlychat_required = effective_mode == "onlychat"
    if effective_mode == "agent":
        msg = "Auto For AI(AI Agent 모드)가 재개되었습니다. OnlyChat 없이 AI 에이전트가 직접 작업을 진행할 수 있습니다."
    elif onlychat_running:
        msg = "Auto For AI가 재개되었습니다."
    else:
        msg = "Auto For AI 일시중지가 해제되었지만, OnlyChat 모드에서는 유저가 OnlyChat을 백그라운드에서 실행해야 진행이 시작됩니다. (OnlyChat 없이 진행하려면 executionMode='agent'로 설정하세요.)"
    return {
        "ok": True,
        "paused": False,
        "executionMode": mode_info["configured"],
        "effectiveMode": effective_mode,
        "onlyChatRequired": onlychat_required,
        "canRun": onlychat_running or not onlychat_required,
        "onlyChatRunning": onlychat_running,
        "onlyChatEndpoint": endpoint,
        "onlyChatPaused": bool(updated.get("onlychatPaused", True)),
        "pauseState": updated,
        "message": msg,
    }


def tool_auto_for_ai_tasks_list(args: Dict[str, Any]) -> Dict[str, Any]:
    project_filter = str(args.get("project") or "").strip().lower()
    status_filter = str(args.get("status") or "").strip().lower()
    limit = int(args.get("limit") or 15)
    limit = max(1, min(limit, 100))

    ledger = doctor_mod.sync_task_ledger()
    raw_notes = [n for n in (ledger.get("notes") or []) if not doctor_mod.is_note_deleted(n)]
    raw_handoffs = [h for h in (ledger.get("handoffs") or []) if not _is_deleted_handoff(h)]

    if project_filter:
        raw_notes = [n for n in raw_notes if _matches_project_filter(n, project_filter)]
        raw_handoffs = [h for h in raw_handoffs if _matches_project_filter(h, project_filter)]
    if status_filter:
        raw_notes = [n for n in raw_notes if str(n.get("status") or "").lower() == status_filter]
        raw_handoffs = [h for h in raw_handoffs if str(h.get("status") or "").lower() == status_filter]

    compact_notes = []
    for n in raw_notes[:limit]:
        mac_items = list(n.get("pendingMacItems") or [])
        win_items = list(n.get("pendingWindowsItems") or [])
        compact_notes.append({
            "id": n.get("id"),
            "title": str(n.get("title") or "")[:100],
            "project": n.get("project"),
            "relatedProjects": list(n.get("relatedProjects") or []),
            "status": n.get("status"),
            "urgent": bool(n.get("urgent")),
            "priorityFlag": bool(n.get("priorityFlag")),
            "dualOsStatus": n.get("dualOsStatus"),
            "pendingMacCount": len(mac_items),
            "pendingMacPreview": [str(x)[:140] for x in mac_items[:3]],
            "pendingWindowsCount": len(win_items),
            "updatedAt": n.get("updatedAt"),
        })

    return {
        "ok": True,
        "counts": ledger.get("counts") or {},
        "matchedNotes": len(raw_notes),
        "matchedHandoffs": len(raw_handoffs),
        "notes": compact_notes,
        "handoffs": raw_handoffs[:limit],
    }


def tool_auto_for_ai_sync_once(args: Dict[str, Any]) -> Dict[str, Any]:
    onlychat_url = (args.get("onlychatUrl") or "").strip() or None
    endpoint = sync_mod.discover_onlychat_endpoint(onlychat_url)
    config = state_mod.read_auto_for_ai_config()
    mode_info = _resolve_execution_mode(args, endpoint is not None, config=config)
    effective_mode = mode_info["effective"]
    dry_run = bool(args.get("dryRun", False))

    if effective_mode == "agent":
        if not dry_run:
            pause_state = state_mod.read_auto_for_ai_state()
            if pause_state.get("paused"):
                return {
                    "ok": True,
                    "executionMode": mode_info["configured"],
                    "effectiveMode": "agent",
                    "onlyChatRequired": False,
                    "paused": True,
                    "skipped": True,
                    "skippedReason": "auto_for_ai_paused",
                    "pauseState": pause_state,
                }

        limit = int(args.get("maxBatch") or 5)
        project_filter = str(args.get("project") or "").strip()
        collected = _collect_agent_tasks(
            project_filter=project_filter,
            limit=max(1, min(limit, 20)),
            include_body=not dry_run,
        )
        hygiene_result: Optional[Dict[str, Any]] = None
        if not dry_run:
            try:
                hygiene_result = hygiene_mod.cleanup_notes(dry_run=False, delete_empty=True)
            except Exception as exc:
                hygiene_result = {"ok": False, "error": str(exc)}

        runner = str(args.get("agentRunner") or config.get("agentRunner") or "auto")
        execute = bool(args.get("execute", False))
        execution_result: Optional[Dict[str, Any]] = None
        if execute and not dry_run and collected["tasks"]:
            top_task = collected["tasks"][0]
            if runner == "mcp_self":
                execution_result = {
                    "ok": True,
                    "runner": "mcp_self",
                    "prompt": _build_agent_prompt(top_task),
                    "message": "mcp_self 모드: 호출한 AI 에이전트가 직접 위 작업을 수행하고 auto_for_ai_mark_item으로 완료 처리하세요.",
                }
            else:
                execution_result = _run_headless_agent(
                    runner,
                    _build_agent_prompt(top_task),
                    cwd=(args.get("cwd") or None),
                )

        return {
            "ok": True,
            "executionMode": mode_info["configured"],
            "effectiveMode": "agent",
            "onlyChatRequired": False,
            "dryRun": dry_run,
            "agentRunner": runner,
            "counts": collected["counts"],
            "agentTasks": collected["tasks"],
            "handoffs": collected["handoffs"],
            "execution": execution_result,
            "hygiene": hygiene_result,
            "howToProceed": (
                "AI Agent 모드(OnlyChat 불필요): 반환된 agentTasks의 pendingMacItems를 직접 처리하고 "
                "auto_for_ai_mark_item(noteId, matchText, status='completed'|'failed', detail)로 결과를 반영하세요."
            ),
        }

    ns = argparse.Namespace(
        dry_run=dry_run,
        once=True,
        onlychat_url=onlychat_url,
        state_file=None,
        min_chars=int(args.get("minChars") or 15),
        idle_seconds=int(args.get("idleSeconds") or 180),
        max_batch=int(args.get("maxBatch") or 5),
        boot_onlychat=False,
        require_onlychat=bool(args.get("requireOnlychat", False)),
        baseline_only=False,
        force=bool(args.get("force", False)),
        skip_stage1=bool(args.get("skipStage1", False)),
    )
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = sync_mod.run_sync(ns)
    raw_out = buf.getvalue().strip()
    parsed: Any = raw_out
    if raw_out:
        try:
            parsed = json.loads(raw_out)
        except Exception:
            pass
    hygiene_result = None
    if rc == 0 and not ns.dry_run:
        try:
            hygiene_result = hygiene_mod.cleanup_notes(dry_run=False, delete_empty=True)
        except Exception as exc:
            hygiene_result = {"ok": False, "error": str(exc)}
    return {
        "ok": rc == 0,
        "executionMode": mode_info["configured"],
        "effectiveMode": "onlychat",
        "onlyChatRequired": True,
        "exitCode": rc,
        "result": parsed,
        "hygiene": hygiene_result,
    }


def _send_completion_notification(title: str, message: str) -> None:
    if sys.platform != "darwin":
        return
    try:
        safe_title = title.replace('"', '\\"')[:80]
        safe_msg = message.replace('"', '\\"')[:160]
        subprocess.run(
            [
                "osascript",
                "-e",
                f'display notification "{safe_msg}" with title "Auto For AI 완료" subtitle "{safe_title}"',
            ],
            check=False,
            capture_output=True,
            timeout=3,
        )
    except Exception:
        pass


def tool_auto_for_ai_normalize_inputs(args: Dict[str, Any]) -> Dict[str, Any]:
    """Detect and convert user-added unformatted lines in For AI note bodies into `- [ ]` checklist items."""
    note_id = str(args.get("noteId") or "").strip()
    project_filter = str(args.get("project") or "").strip().lower()
    dry_run = bool(args.get("dryRun", False))

    blue_token = sync_mod.discover_bluecloud_token()
    if not blue_token:
        raise RuntimeError("BlueCloud token not found")
    notes_resp = sync_mod.api_request("GET", "/api/user/notes-sync", blue_token)
    raw_notes = list(notes_resp.get("notes") or [])
    deleted_map = doctor_mod.build_deleted_note_map(notes_resp.get("deletedIds") or [])

    results: List[Dict[str, Any]] = []
    updated_notes: List[Dict[str, Any]] = []
    for n in raw_notes:
        if doctor_mod.is_note_deleted(n, deleted_map):
            continue
        nid = str(n.get("id") or "")
        if note_id and nid != note_id:
            continue
        if project_filter and not _matches_project_filter(n, project_filter):
            continue
        body = str(n.get("body") or "")
        new_body, converted = _normalize_user_added_inputs(body)
        if not converted:
            continue
        results.append({
            "noteId": nid,
            "title": str(n.get("title") or ""),
            "convertedCount": len(converted),
            "convertedItems": converted,
        })
        if not dry_run:
            plat = sync_mod.current_platform()
            now_utc = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
            updated_note = dict(n)
            updated_note["body"] = new_body
            updated_note["updatedAt"] = now_utc
            updated_note["lastModifiedByPlatform"] = plat
            updated_notes.append(updated_note)

    if not dry_run and updated_notes:
        # Keep the original bodies so a bad conversion can be restored.
        ids = {str(n.get("id")) for n in updated_notes}
        backup = os.path.expanduser(f"~/.for_ai_bridge/backups/normalize-{time.time_ns()}.json")
        os.makedirs(os.path.dirname(backup), exist_ok=True)
        with open(backup, "w", encoding="utf-8") as fh:
            json.dump([n for n in raw_notes if str(n.get("id")) in ids], fh, ensure_ascii=False)
        plat = sync_mod.current_platform()
        now_utc = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        sync_mod.api_request(
            "POST",
            "/api/user/notes-sync",
            blue_token,
            payload={
                "notes": updated_notes,
                "deletedIds": [],
                "platform": plat,
                "updatedAt": now_utc,
            },
        )
        doctor_mod.sync_task_ledger()

    return {
        "ok": True,
        "dryRun": dry_run,
        "normalizedNotesCount": len(results),
        "totalConvertedItems": sum(r["convertedCount"] for r in results),
        "results": results,
    }


def tool_auto_for_ai_mark_item(args: Dict[str, Any]) -> Dict[str, Any]:
    note_id = str(args.get("noteId") or "").strip()
    match_text = str(args.get("matchText") or "").strip()
    status = str(args.get("status") or "completed").strip()
    detail = str(args.get("detail") or "").strip()
    if not note_id or not match_text:
        raise ValueError("noteId와 matchText는 필수입니다.")
    return doctor_mod.mark_note_item_remote(note_id, match_text, status=status, detail=detail)


def tool_auto_for_ai_doctor(args: Dict[str, Any]) -> Dict[str, Any]:
    repair = bool(args.get("repair", False))
    min_free_gb = float(args.get("minFreeGb") or 20.0)
    return doctor_mod.run_health_check(repair=repair, min_free_gb=min_free_gb)


def tool_auto_for_ai_cleanup(args: Dict[str, Any]) -> Dict[str, Any]:
    dry_run = bool(args.get("dryRun", False))
    delete_empty = bool(args.get("deleteEmpty", True))
    return hygiene_mod.cleanup_notes(dry_run=dry_run, delete_empty=delete_empty)


def tool_auto_for_ai_setup(args: Dict[str, Any]) -> Dict[str, Any]:
    """Set up Auto For AI completely via MCP without OnlyChat."""
    token = sync_mod.discover_bluecloud_token()
    if not token:
        return {"ok": False, "blueCloudConnected": False, "error": "BlueCloud token not found"}

    min_free_gb = float(args.get("minFreeGb") or 20.0)
    doctor_res = doctor_mod.run_health_check(repair=True, min_free_gb=min_free_gb)

    cleanup_res = hygiene_mod.cleanup_notes(
        dry_run=bool(args.get("dryRun", False)),
        delete_empty=bool(args.get("deleteEmpty", True)),
    )

    resume = bool(args.get("resume", False))
    if resume:
        pause_state = state_mod.set_auto_for_ai_paused(False, actor="mcp-setup")
    else:
        pause_state = state_mod.read_auto_for_ai_state()

    return {
        "ok": True,
        "mode": "mcp-direct",
        "onlyChatRequired": False,
        "blueCloudConnected": True,
        "paused": bool(pause_state.get("paused", False)),
        "pauseState": pause_state,
        "doctor": doctor_res,
        "hygiene": cleanup_res,
    }


def tool_auto_for_ai_configure(args: Dict[str, Any]) -> Dict[str, Any]:
    """Read or update Auto For AI execution mode (onlychat vs agent), session-split, and model/difficulty routing config."""
    mutating_keys = (
        "executionMode",
        "agentRunner",
        "autoContinue",
        "defaultDurationMinutes",
        "sessionMode",
        "defaultDifficulty",
        "defaultModel",
        "defaultTierId",
        "preferredModels",
        "excludedModels",
        "difficultyTiers",
    )
    patch = {k: args[k] for k in mutating_keys if k in args}
    if patch:
        actor = str(args.get("actor") or "mcp-agent")
        config = state_mod.update_auto_for_ai_config(patch, actor=actor)
    else:
        config = state_mod.read_auto_for_ai_config()

    available_tiers: List[Dict[str, Any]] = []
    available_models: List[str] = []
    endpoint = sync_mod.discover_onlychat_endpoint((args.get("onlychatUrl") or "").strip() or None)
    if endpoint:
        try:
            st = _onlychat_json(endpoint, "/api/forai-feedback/status")
            for t in st.get("tiers") or []:
                if isinstance(t, dict):
                    available_tiers.append({
                        "id": t.get("id"),
                        "model": t.get("model"),
                        "provider": t.get("provider"),
                        "enabled": t.get("enabled"),
                    })
            available_models = [str(m) for m in (st.get("routerModels") or []) if m]
        except Exception:
            pass

    return {
        "ok": True,
        "updated": bool(patch),
        "config": config,
        "onlyChatEndpoint": endpoint,
        "availableTiers": available_tiers,
        "availableModels": available_models,
        "availableAgentRunners": _detect_agent_runners(),
    }


def tool_auto_for_ai_agent_next(args: Dict[str, Any]) -> Dict[str, Any]:
    """Fetch next actionable For AI tasks directly from BlueCloud for AI Agent execution (no OnlyChat required)."""
    ignore_paused = bool(args.get("ignorePaused", False))
    pause_state = state_mod.read_auto_for_ai_state()
    if pause_state.get("paused") and not ignore_paused:
        return {
            "ok": True,
            "paused": True,
            "onlyChatRequired": False,
            "tasks": [],
            "handoffs": [],
            "message": "Auto For AI가 일시중지 상태입니다. auto_for_ai_resume 또는 ignorePaused=true를 사용하세요.",
        }

    limit = max(1, min(int(args.get("limit") or 5), 20))
    project_filter = str(args.get("project") or "").strip()
    note_id = str(args.get("noteId") or "").strip()
    include_body = bool(args.get("includeBody", True))
    # Startup check: checklist every free-form input first; do not start if that fails.
    try:
        preflight = tool_auto_for_ai_normalize_inputs({})
    except Exception as exc:
        return {"ok": False, "tasks": [], "handoffs": [], "message": f"시작 점검 실패, 작업을 시작하지 않았습니다: {exc}"}
    collected = _collect_agent_tasks(
        project_filter=project_filter,
        note_id=note_id,
        limit=limit,
        include_body=include_body,
    )
    config = state_mod.read_auto_for_ai_config()
    auto_continue = bool(config.get("autoContinue", True))
    now_ms = int(time.time() * 1000)
    deadline_ms = args.get("deadlineMs")
    if deadline_ms is None and args.get("durationMinutes") is not None:
        try:
            mins = float(args["durationMinutes"])
            if mins > 0:
                deadline_ms = now_ms + int(mins * 60_000)
        except (TypeError, ValueError):
            deadline_ms = None
    remaining_seconds = max(0, int((int(deadline_ms) - now_ms) / 1000)) if deadline_ms else None

    unstructured_total = sum(int(t.get("unstructuredCount") or 0) for t in collected["tasks"])
    needs_normalization = unstructured_total > 0
    host_client = _detect_host_client()

    if host_client == "codex":
        how_to_proceed = (
            "PRE-FLIGHT CHECKLIST NORMALIZATION: If needsChecklistNormalization is true (unstructuredTotal > 0), "
            "FIRST call auto_for_ai_normalize_inputs to convert user-added free-form inputs in For AI note bodies "
            "into `- [ ]` checklist items before starting the first slice so nothing is missed. "
            "CODEX PER-SLICE THREAD POLICY: Do NOT run multiple features in one bloated thread and NEVER call "
            "Antigravity's ConversationService/CreateConversation from Codex. "
            "Execute ONE feature/slice (one pendingMacItem or handoff) in the current thread, verify with focused tests, "
            "and immediately check off with auto_for_ai_mark_item(noteId, matchText, status='completed'|'failed', detail). "
            "Then re-check auto_for_ai_agent_next(project=..., deadlineMs=...). "
            "If remaining items > 0 and (remainingSeconds is null or remainingSeconds > 0), spawn the next slice in a "
            "fresh 0-MB Codex thread via `~/.codex/bin/codex-slice run` (or `auto_for_ai_agent_run(runner='codex')`), "
            "passing the remaining deadlineMs and project/noteId, and end the current thread cleanly. "
            "If remaining items == 0 or time budget has expired, summarize completed/remaining items and stop."
        )
    else:
        how_to_proceed = (
            "PRE-FLIGHT CHECKLIST NORMALIZATION: If needsChecklistNormalization is true (unstructuredTotal > 0), "
            "FIRST call auto_for_ai_normalize_inputs to convert user-added free-form inputs in For AI note bodies "
            "into `- [ ]` checklist items before starting the first slice so nothing is missed. "
            "PER-SLICE NEW CHAT POLICY: Execute ONE feature/slice (one pendingMacItem or task) in the current chat, "
            "verify with focused tests, and immediately check off with auto_for_ai_mark_item (if 503 occurs, retry once; "
            "if still 503, note it in the next prompt and continue). "
            "Then re-check auto_for_ai_agent_next. If remaining items > 0 and remainingSeconds > 0 (within time budget), "
            "spawn a fresh chat via POST http://$ANTIGRAVITY_LS_ADDRESS/product.v1.ConversationService/CreateConversation "
            "(NEVER exa.language_server_pb.LanguageServerService) with headers "
            "'Content-Type: application/json', 'Connect-Protocol-Version: 1', and "
            "'x-antigravity-csrf-token: $ANTIGRAVITY_CSRF_TOKEN' (NEVER x-codeium-csrf-token), and JSON body "
            "'{\"model\": \"<same_model>\", \"projectId\": \"$ANTIGRAVITY_PROJECT_ID\", \"tags\": [\"auto-for-ai\"], "
            "\"prompt\": [{\"text\": \"...\"}]}' (prompt MUST be a list of {text} objects, see conversations skill). "
            "Keep the initial/specified model without upgrading. "
            "If remaining items == 0 or time budget has expired, do NOT create a new chat; summarize completed and remaining items and stop."
        )

    return {
        "ok": True,
        "mode": "agent",
        "clientHost": host_client,
        "onlyChatRequired": False,
        "paused": bool(pause_state.get("paused")),
        "autoContinue": auto_continue,
        "defaultDurationMinutes": int(config.get("defaultDurationMinutes") or 10),
        "deadlineMs": int(deadline_ms) if deadline_ms else None,
        "remainingSeconds": remaining_seconds,
        "startupCheck": {
            "normalizedNotes": preflight["normalizedNotesCount"],
            "convertedItems": preflight["totalConvertedItems"],
        },
        # Feature (project) order, following the priority order of the tasks.
        "processingOrder": list(dict.fromkeys(str(t.get("project") or t.get("title") or "") for t in collected["tasks"])),
        "needsChecklistNormalization": needs_normalization,
        "unstructuredTotal": unstructured_total,
        "counts": collected["counts"],
        "tasks": collected["tasks"],
        "handoffs": collected["handoffs"],
        "howToProceed": how_to_proceed,
    }


def tool_auto_for_ai_agent_run(args: Dict[str, Any]) -> Dict[str, Any]:
    """Execute a pending For AI task using a local AI agent CLI (codex/claude/dsh/gemini) or return prompt for mcp_self."""
    pause_state = state_mod.read_auto_for_ai_state()
    if pause_state.get("paused") and not bool(args.get("ignorePaused", False)):
        return {
            "ok": True,
            "paused": True,
            "skipped": True,
            "skippedReason": "auto_for_ai_paused",
            "onlyChatRequired": False,
        }

    config = state_mod.read_auto_for_ai_config()
    runner = str(args.get("runner") or config.get("agentRunner") or "auto").strip()
    if runner not in state_mod.VALID_AGENT_RUNNERS:
        raise ValueError(f"Invalid runner: {runner}. Valid: {', '.join(state_mod.VALID_AGENT_RUNNERS)}")

    note_id = str(args.get("noteId") or "").strip()
    project_filter = str(args.get("project") or "").strip()
    collected = _collect_agent_tasks(
        project_filter=project_filter,
        note_id=note_id,
        limit=1,
        include_body=True,
    )
    tasks = collected["tasks"]
    if not tasks:
        return {
            "ok": True,
            "mode": "agent",
            "onlyChatRequired": False,
            "dispatched": False,
            "message": "실행할 대기 중인 For AI 작업이 없습니다.",
        }

    task = tasks[0]
    single_slice = str(config.get("sessionMode") or "per_feature").strip() == "per_feature"
    prompt = _build_agent_prompt(task, single_slice=single_slice)
    dry_run = bool(args.get("dryRun", False))
    if dry_run or runner == "mcp_self":
        return {
            "ok": True,
            "mode": "agent",
            "onlyChatRequired": False,
            "dispatched": False,
            "dryRun": dry_run,
            "runner": runner,
            "task": task,
            "prompt": prompt,
            "message": (
                "dryRun 모드입니다."
                if dry_run
                else "mcp_self 모드: 호출한 AI 에이전트가 직접 위 작업을 수행하고 auto_for_ai_mark_item으로 완료 처리하세요."
            ),
        }

    timeout = max(30, min(int(args.get("timeoutSeconds") or 300), 1800))
    cwd = (args.get("cwd") or "").strip() or None
    configured_model = str(config.get("defaultModel") or "").strip()
    effort = str(args.get("effort") or config.get("defaultDifficulty") or "medium").strip() or "medium"
    default_model = configured_model or ("gpt-5.6-luna" if runner == "codex" else "flash")
    model = str(args.get("model") or default_model).strip() or default_model
    title = f"Auto For AI: {task.get('title') or task.get('noteId') or 'Task'}"
    exec_res = _run_headless_agent(
        runner,
        prompt,
        cwd=cwd,
        timeout=timeout,
        title=title,
        model=model,
        effort=effort,
    )
    return {
        "ok": exec_res["ok"],
        "mode": "agent",
        "onlyChatRequired": False,
        "dispatched": True,
        "task": {
            "noteId": task["noteId"],
            "title": task["title"],
            "project": task["project"],
            "pendingMacCount": task["pendingMacCount"],
        },
        "execution": exec_res,
    }


def tool_auto_for_ai_onlychat_tasks(args: Dict[str, Any]) -> Dict[str, Any]:
    endpoint = sync_mod.discover_onlychat_endpoint((args.get("onlychatUrl") or "").strip() or None)
    if not endpoint:
        return {
            "ok": False,
            "onlyChatRunning": False,
            "tasks": [],
            "error": "OnlyChat이 백그라운드에서 실행 중이 아닙니다.",
        }
    token = sync_mod.discover_onlychat_token()
    try:
        data = _onlychat_json(endpoint, "/api/integrations/for-ai/feedback", token=token)
        return {
            "ok": True,
            "onlyChatRunning": True,
            "onlyChatEndpoint": endpoint,
            "tasks": data.get("tasks") or [],
        }
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403, 404):
            fb = _onlychat_json(endpoint, "/api/forai-feedback/status")
            active_ids = list(fb.get("activeNoteIds") or [])
            return {
                "ok": True,
                "onlyChatRunning": True,
                "onlyChatEndpoint": endpoint,
                "source": "forai-feedback/status",
                "runningCount": fb.get("runningCount", 0),
                "pendingCount": fb.get("pendingCount", 0),
                "tasks": [{"noteId": nid, "state": "running"} for nid in active_ids[:30]],
            }
        raise


def tool_auto_for_ai_onlychat_control(args: Dict[str, Any]) -> Dict[str, Any]:
    feedback_id = str(args.get("feedbackId") or "").strip()
    action = str(args.get("action") or "").strip()
    if not feedback_id or action not in ("pause", "resume"):
        raise ValueError("feedbackId와 action(pause|resume)이 필요합니다.")
    endpoint = sync_mod.discover_onlychat_endpoint((args.get("onlychatUrl") or "").strip() or None)
    if not endpoint:
        raise RuntimeError("OnlyChat이 백그라운드에서 실행 중이 아닙니다.")
    token = sync_mod.discover_onlychat_token()
    return _onlychat_json(
        endpoint,
        f"/api/integrations/for-ai/feedback/{feedback_id}/{action}",
        method="POST",
        token=token,
        payload={},
    )


TOOLS: List[Dict[str, Any]] = [
    {
        "name": "auto_for_ai_status",
        "description": "Check Auto For AI status: whether OnlyChat is running in background, whether Auto For AI is paused, disk health, and task ledger counts.",
        "inputSchema": {
            "type": "object",
            "properties": {"onlychatUrl": {"type": "string"}},
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_pause",
        "description": "Pause Auto For AI persistently until the user clicks Resume in For AI.app or calls auto_for_ai_resume.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "reason": {"type": "string"},
                "actor": {"type": "string"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_resume",
        "description": "Resume Auto For AI from paused state. Progression still requires OnlyChat to be running in background.",
        "inputSchema": {
            "type": "object",
            "properties": {"actor": {"type": "string"}},
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_tasks_list",
        "description": "List Auto For AI tasks from BlueCloud/ledger (usable by any AI agent without Auto Router).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "project": {"type": "string"},
                "status": {"type": "string", "enum": ["pending", "running", "completed", "failed"]},
                "limit": {"type": "integer", "minimum": 1, "maximum": 200},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_sync_once",
        "description": (
            "Run one Auto For AI sync/dispatch pass. In 'onlychat' mode, dispatches to OnlyChat. "
            "In 'agent' mode (or 'auto' when OnlyChat is down), collects pending tasks directly from BlueCloud without OnlyChat."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "mode": {"type": "string", "enum": ["onlychat", "agent", "auto"]},
                "executionMode": {"type": "string", "enum": ["onlychat", "agent", "auto"]},
                "agentRunner": {"type": "string", "enum": ["auto", "mcp_self", "codex", "claude", "dsh", "gemini"]},
                "execute": {"type": "boolean"},
                "project": {"type": "string"},
                "cwd": {"type": "string"},
                "dryRun": {"type": "boolean"},
                "force": {"type": "boolean"},
                "skipStage1": {"type": "boolean"},
                "idleSeconds": {"type": "integer", "minimum": 0},
                "maxBatch": {"type": "integer", "minimum": 1, "maximum": 20},
                "onlychatUrl": {"type": "string"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_mark_item",
        "description": "Mark a For AI note task item completed, failed, or pending in BlueCloud and local task ledger.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "noteId": {"type": "string"},
                "matchText": {"type": "string"},
                "status": {"type": "string", "enum": ["completed", "failed", "pending"]},
                "detail": {"type": "string"},
            },
            "required": ["noteId", "matchText", "status"],
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_doctor",
        "description": "Run Auto For AI health check (Space Keeper disk guard, Router, OnlyChat, task ledger).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "repair": {"type": "boolean"},
                "minFreeGb": {"type": "number"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_setup",
        "description": "Set up Auto For AI via MCP without OnlyChat (verifies BlueCloud, repairs health/ledger, cleans up messy notes, and optionally resumes).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "resume": {"type": "boolean"},
                "dryRun": {"type": "boolean"},
                "deleteEmpty": {"type": "boolean"},
                "minFreeGb": {"type": "number"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_cleanup",
        "description": "Clean up For AI notes (prune completed [x] items, deduplicate pending items, archive empty notes) with automatic backup.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "dryRun": {"type": "boolean"},
                "deleteEmpty": {"type": "boolean"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_onlychat_tasks",
        "description": "List active OnlyChat For AI tasks if OnlyChat is running in the background.",
        "inputSchema": {
            "type": "object",
            "properties": {"onlychatUrl": {"type": "string"}},
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_onlychat_control",
        "description": "Pause or resume a specific OnlyChat feedback task by feedbackId.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "feedbackId": {"type": "string"},
                "action": {"type": "string", "enum": ["pause", "resume"]},
                "onlychatUrl": {"type": "string"},
            },
            "required": ["feedbackId", "action"],
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_configure",
        "description": (
            "Read or configure Auto For AI executionMode ('onlychat' | 'agent' | 'auto'), "
            "agentRunner ('auto' | 'mcp_self' | 'codex' | 'claude' | 'dsh' | 'gemini'), "
            "session splitting (per_feature vs reuse), and model/difficulty-tier routing."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "executionMode": {"type": "string", "enum": ["onlychat", "agent", "auto"]},
                "agentRunner": {"type": "string", "enum": ["auto", "mcp_self", "codex", "claude", "dsh", "gemini"]},
                "sessionMode": {"type": "string", "enum": ["per_feature", "reuse"]},
                "defaultDifficulty": {"type": "string", "enum": ["low", "medium", "high"]},
                "defaultModel": {"type": "string"},
                "defaultTierId": {"type": "string"},
                "preferredModels": {"type": "array", "items": {"type": "string"}},
                "excludedModels": {"type": "array", "items": {"type": "string"}},
                "difficultyTiers": {
                    "type": "object",
                    "properties": {
                        "low": {"type": "object"},
                        "medium": {"type": "object"},
                        "high": {"type": "object"},
                    },
                },
                "actor": {"type": "string"},
                "onlychatUrl": {"type": "string"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_agent_next",
        "description": (
            "AI Agent mode: fetch next actionable For AI notes/checklists and handoffs directly from BlueCloud "
            "without OnlyChat, so the AI agent itself can execute them and call auto_for_ai_mark_item."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "project": {"type": "string"},
                "noteId": {"type": "string"},
                "limit": {"type": "integer", "minimum": 1, "maximum": 20},
                "includeBody": {"type": "boolean"},
                "ignorePaused": {"type": "boolean"},
                "durationMinutes": {"type": "number", "minimum": 1},
                "deadlineMs": {"type": "integer", "minimum": 0},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_agent_run",
        "description": (
            "AI Agent mode: open a new chat/session and execute a pending For AI task using "
            "Antigravity, Codex (ChatGPT), Claude, dsh, or gemini, or return the task prompt for mcp_self."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "noteId": {"type": "string"},
                "project": {"type": "string"},
                "runner": {"type": "string", "enum": ["auto", "antigravity", "mcp_self", "codex", "claude", "dsh", "gemini"]},
                "model": {"type": "string"},
                "cwd": {"type": "string"},
                "timeoutSeconds": {"type": "integer", "minimum": 30, "maximum": 1800},
                "dryRun": {"type": "boolean"},
                "ignorePaused": {"type": "boolean"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_normalize_inputs",
        "description": (
            "Detect user-added unformatted/free-form lines in For AI note bodies and convert them "
            "into `- [ ]` checklist items before starting Auto FOR AI work."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "noteId": {"type": "string"},
                "project": {"type": "string"},
                "dryRun": {"type": "boolean"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_check_update",
        "description": "Check the FOR AI & FOR AI MCP git repository for available updates.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "remote": {"type": "string"},
                "branch": {"type": "string"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "auto_for_ai_apply_update",
        "description": "Safely pull and apply available FOR AI & FOR AI MCP updates (fast-forward only unless force=true).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "remote": {"type": "string"},
                "branch": {"type": "string"},
                "force": {"type": "boolean"},
            },
            "additionalProperties": False,
        },
    },
]

TOOL_HANDLERS = {
    "auto_for_ai_status": tool_auto_for_ai_status,
    "auto_for_ai_pause": tool_auto_for_ai_pause,
    "auto_for_ai_resume": tool_auto_for_ai_resume,
    "auto_for_ai_tasks_list": tool_auto_for_ai_tasks_list,
    "auto_for_ai_sync_once": tool_auto_for_ai_sync_once,
    "auto_for_ai_mark_item": tool_auto_for_ai_mark_item,
    "auto_for_ai_normalize_inputs": tool_auto_for_ai_normalize_inputs,
    "auto_for_ai_doctor": tool_auto_for_ai_doctor,
    "auto_for_ai_setup": tool_auto_for_ai_setup,
    "auto_for_ai_configure": tool_auto_for_ai_configure,
    "auto_for_ai_cleanup": tool_auto_for_ai_cleanup,
    "auto_for_ai_onlychat_tasks": tool_auto_for_ai_onlychat_tasks,
    "auto_for_ai_onlychat_control": tool_auto_for_ai_onlychat_control,
    "auto_for_ai_agent_next": tool_auto_for_ai_agent_next,
    "auto_for_ai_agent_run": tool_auto_for_ai_agent_run,
    "auto_for_ai_check_update": tool_auto_for_ai_check_update,
    "auto_for_ai_apply_update": tool_auto_for_ai_apply_update,
}


def handle_rpc_message(msg: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    method = msg.get("method")
    msg_id = msg.get("id")
    params = msg.get("params") or {}

    if method == "initialize":
        client_info = params.get("clientInfo")
        if isinstance(client_info, dict):
            _CLIENT_INFO.clear()
            _CLIENT_INFO.update(client_info)
        result = {
            "protocolVersion": PROTOCOL_VERSION,
            "capabilities": {"tools": {}},
            "serverInfo": SERVER_INFO,
        }
    elif method == "notifications/initialized":
        return None
    elif method == "tools/list":
        result = {"tools": TOOLS}
    elif method == "tools/call":
        name = str(params.get("name") or "")
        arguments = params.get("arguments") or {}
        handler = TOOL_HANDLERS.get(name)
        if handler is None:
            return {
                "jsonrpc": "2.0",
                "id": msg_id,
                "error": {"code": -32601, "message": f"Unknown tool: {name}"},
            }
        try:
            value = handler(arguments)
            result = {
                "content": [{"type": "text", "text": json.dumps(value, ensure_ascii=False, indent=2)}],
                "isError": False,
            }
        except Exception as exc:
            result = {
                "content": [{"type": "text", "text": f"Error: {exc}"}],
                "isError": True,
            }
    elif msg_id is None:
        return None
    else:
        return {
            "jsonrpc": "2.0",
            "id": msg_id,
            "error": {"code": -32601, "message": f"Method not found: {method}"},
        }

    if msg_id is None:
        return None
    return {"jsonrpc": "2.0", "id": msg_id, "result": result}


def serve_stdio() -> int:
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError as exc:
            sys.stdout.write(
                json.dumps({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": str(exc)}})
                + "\n"
            )
            sys.stdout.flush()
            continue
        resp = handle_rpc_message(msg)
        if resp is not None:
            sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            sys.stdout.flush()
    return 0


if __name__ == "__main__":
    raise SystemExit(serve_stdio())
