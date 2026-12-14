#!/usr/bin/env python3
"""
Auto For AI health doctor, Space Keeper capacity guard, data-driven task ledger
(read & write BlueCloud notes + local ledger), and direct agy/codex fallback.
"""

import argparse
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

BRIDGE_DIR = Path(__file__).resolve().parent
if str(BRIDGE_DIR) not in sys.path:
    sys.path.insert(0, str(BRIDGE_DIR))

import for_ai_onlychat_sync as sync_mod
import for_ai_stage1_structurer as stage1_mod

DEFAULT_STORAGE_GUARD = Path(os.environ.get("FOR_AI_STORAGE_GUARD") or (Path.home() / "bin/storage-guard"))
DEFAULT_STEWARD_SCRIPT = Path(os.environ.get("FOR_AI_STEWARD_SCRIPT") or (Path.home() / ".local/share/space-steward/steward.py"))
DEFAULT_AGY_BIN = Path(os.environ.get("FOR_AI_AGY_BIN") or (Path.home() / ".local/bin/agy"))
DEFAULT_CODEX_BIN = Path(shutil.which("codex") or "/opt/homebrew/bin/codex")
DEFAULT_LEDGER_PATH = Path.home() / "Library/Application Support/For_AI/task_ledger.json"

_FAIL_TAG_RE = re.compile(r"\s*\[실패:[^\]]*\]\s*$")
_LIST_LINE_RE = re.compile(r"^(\s*(?:[-*]|\d+[.)])\s+)(?:\[([ xX])\]\s+)?(.+?)\s*$")
_SECTION_HEAD_RE = re.compile(r"^\s{0,3}#{2,3}\s+.*\[(Windows|Mac|iOS)\]\s*$", re.IGNORECASE)
_PROJECT_TAG_RE = re.compile(r"\[project:([a-z0-9_-]+)\]", re.IGNORECASE)
_TARGET_PROJECT_TAG_RE = re.compile(r"^\[대상\s*프로젝트\]\s*`?([a-z0-9_-]+|셀라|세콤)`?\s*$", re.IGNORECASE)
_TARGET_APP_LINE_RE = re.compile(
    r"^(?:[-*]\s+)?(?:\*\*)?(?:대상\s*앱|대상\s*프로젝트|대표\s*앱)(?:\*\*)?\s*:\s*(.+)$",
    re.IGNORECASE,
)
_TARGET_RELATED_PAREN_RE = re.compile(r"\(\s*연관(?:\s*(?:앱|프로젝트))?\s*:\s*([^)]+)\)")
_STANDALONE_PROJECT_LINE_RE = re.compile(
    r"^(?:[-*]\s+)?(?:\*\*)?project(?:\*\*)?\s*:\s*`?([a-z0-9_-]+|셀라|세콤)`?\s*$",
    re.IGNORECASE,
)
_RELATED_LINE_RE = re.compile(
    r"^(?:[-*]\s+)?(?:\*\*)?(?:연관(?:\s*(?:앱|프로젝트))?|related[_\s-]*(?:projects?|apps?))(?:\*\*)?\s*:\s*(.+)$",
    re.IGNORECASE,
)
_CHECKBOX_PREFIX_RE = re.compile(r"^\s*[-*]\s*\[[ xX]\]")

_PROJECT_SLUG_ALIASES: Dict[str, str] = {
    "for-ai": "for_ai",
    "forai": "for_ai",
    "for ai": "for_ai",
    "memosquare": "for_ai",
    "only-chat": "only_chat",
    "onlychat": "only_chat",
    "only chat": "only_chat",
    "focus-fence": "focus_fence",
    "focusfence": "focus_fence",
    "focus fence": "focus_fence",
    "ff": "focus_fence",
    "errand-radar": "errand_radar",
    "errand radar": "errand_radar",
    "everytime-reminder": "everytime_reminder",
    "everytime reminder": "everytime_reminder",
    "everytime": "everytime_reminder",
    "threef-browser": "threef_browser",
    "threef browser": "threef_browser",
    "3f": "threef_browser",
    "auto_alarm": "risesync",
    "auto-alarm": "risesync",
    "auto alarm": "risesync",
    "moa": "detox",
    "isle": "detox",
    "pomodoro_desktop": "pomodoro",
    "pomodoro-desktop": "pomodoro",
    "auto_pomodoro": "pomodoro",
    "vintage_pomodoro": "pomodoro",
    "selah": "selah",
    "셀라": "selah",
    "secom": "secom",
    "세콤": "secom",
    "aieb": "aieb",
    "plover_steno": "plover_steno",
    "plover-steno": "plover_steno",
}
_IGNORED_PROJECT_SLUGS = {"", "general", "other", "none", "null", "auto", "unknown"}
_TITLE_PROJECT_PATTERNS: Tuple[Tuple[re.Pattern, str], ...] = (
    (re.compile(r"\bselah\b|셀라", re.IGNORECASE), "selah"),
    (re.compile(r"detox|\bmoa\b|디톡스", re.IGNORECASE), "detox"),
    (re.compile(r"focus\s*fence|\bff\b|포커스\s*펜스", re.IGNORECASE), "focus_fence"),
    (re.compile(r"risesync|auto[_ ]alarm|라이즈\s*싱크", re.IGNORECASE), "risesync"),
    (re.compile(r"pomodoro|pomdoro|포모도로", re.IGNORECASE), "pomodoro"),
    (re.compile(r"everytime|수업\s*알리미", re.IGNORECASE), "everytime_reminder"),
    (re.compile(r"only\s*chat|onlychat|only_chat|온리\s*챗", re.IGNORECASE), "only_chat"),
    (re.compile(r"\b3f\b|threef|3f\s*브라우저", re.IGNORECASE), "threef_browser"),
    (re.compile(r"errand|챙겨줘", re.IGNORECASE), "errand_radar"),
    (re.compile(r"secom|세콤", re.IGNORECASE), "secom"),
    (re.compile(r"\baieb\b|ai\s*auto\s*router|ai\s*router", re.IGNORECASE), "aieb"),
    (re.compile(r"plover|속기\s*키보드", re.IGNORECASE), "plover_steno"),
    (re.compile(r"for\s*ai|for_ai|forai|memosquare", re.IGNORECASE), "for_ai"),
)


def normalize_project_slug(value: Any) -> Optional[str]:
    cleaned = str(value or "").strip().strip("`'\"[]()").strip().lower()
    if not cleaned or cleaned in _IGNORED_PROJECT_SLUGS:
        return None
    if cleaned in _PROJECT_SLUG_ALIASES:
        return _PROJECT_SLUG_ALIASES[cleaned]
    if re.match(r"^[a-z0-9][a-z0-9_-]{0,39}$", cleaned):
        return cleaned
    return None


def _parse_slug_list_text(raw: Any) -> List[str]:
    text = str(raw or "").strip()
    if not text:
        return []
    bt = re.findall(r"`([^`]+)`", text)
    tokens = bt if bt else re.split(r"[,/·|]+", text)
    out: List[str] = []
    for tok in tokens:
        slug = normalize_project_slug(tok)
        if slug and slug not in out:
            out.append(slug)
    return out


def _infer_project_from_title(title: str) -> Optional[str]:
    text = str(title or "").strip()
    if not text:
        return None
    for pat, slug in _TITLE_PROJECT_PATTERNS:
        if pat.search(text):
            return slug
    return None


def extract_note_project_metadata(note: Dict[str, Any]) -> Tuple[Optional[str], List[str]]:
    """Extract (primary_project, related_projects) from explicit note metadata and title.

    Never classifies a note based on incidental app mentions in free-form body prose.
    """
    obj = note if isinstance(note, dict) else {}
    primary: Optional[str] = None
    related: List[str] = []

    def _add_related(slug: Optional[str]) -> None:
        if slug and slug != primary and slug not in related:
            related.append(slug)

    def _set_or_add_primary(slug: Optional[str]) -> None:
        nonlocal primary
        if not slug:
            return
        if primary is None:
            primary = slug
            if slug in related:
                related.remove(slug)
        elif slug != primary:
            _add_related(slug)

    for key in ("project", "primaryApp", "primary_app", "appId", "app_id"):
        slug = normalize_project_slug(obj.get(key))
        if slug:
            _set_or_add_primary(slug)
            break

    for key in ("relatedProjects", "related_projects", "relatedApps", "related_apps"):
        val = obj.get(key)
        if isinstance(val, (list, tuple, set)):
            for item in val:
                _add_related(normalize_project_slug(item))
        elif isinstance(val, str):
            for slug in _parse_slug_list_text(val):
                _add_related(slug)

    title_str = str(obj.get("title") or "")
    for m in _PROJECT_TAG_RE.finditer(title_str):
        _set_or_add_primary(normalize_project_slug(m.group(1)))

    body_str = str(obj.get("body") or "")
    in_code_block = False
    in_auto_footer = False
    for raw_line in body_str.splitlines():
        trimmed = raw_line.strip()
        if trimmed.startswith("```") or trimmed.startswith("~~~"):
            in_code_block = not in_code_block
            continue
        if in_code_block:
            continue
        if re.match(r"^##\s*📝\s*원문", trimmed):
            break
        if trimmed.startswith("─── 🤖 Auto FOR AI"):
            in_auto_footer = True
            continue
        if in_auto_footer:
            if re.match(r"^─{3,}", trimmed):
                in_auto_footer = False
            continue
        if not trimmed or trimmed.startswith("[Auto FOR AI 상태]") or re.match(r"^상태\s*:", trimmed):
            continue
        for m in _PROJECT_TAG_RE.finditer(trimmed):
            _set_or_add_primary(normalize_project_slug(m.group(1)))
        if _CHECKBOX_PREFIX_RE.match(raw_line):
            continue
        tm = _TARGET_PROJECT_TAG_RE.match(trimmed)
        if tm:
            _set_or_add_primary(normalize_project_slug(tm.group(1)))
            continue
        am = _TARGET_APP_LINE_RE.match(trimmed)
        if am:
            rhs = am.group(1).strip()
            rm = _TARGET_RELATED_PAREN_RE.search(rhs)
            primary_part = rhs[: rm.start()].strip() if rm else rhs
            bt = re.search(r"`([^`]+)`", primary_part)
            if bt:
                primary_raw = bt.group(1)
            else:
                pm = re.match(r"^([a-z0-9_-]+|셀라|세콤)", primary_part, re.IGNORECASE)
                primary_raw = pm.group(1) if pm else ""
            _set_or_add_primary(normalize_project_slug(primary_raw))
            if rm:
                for slug in _parse_slug_list_text(rm.group(1)):
                    _add_related(slug)
            continue
        sm = _STANDALONE_PROJECT_LINE_RE.match(trimmed)
        if sm:
            _set_or_add_primary(normalize_project_slug(sm.group(1)))
            continue
        rl = _RELATED_LINE_RE.match(trimmed)
        if rl:
            for slug in _parse_slug_list_text(rl.group(1)):
                _add_related(slug)

    if primary is None:
        title_slug = _infer_project_from_title(title_str)
        if title_slug:
            _set_or_add_primary(title_slug)

    return primary, related


def build_deleted_note_map(deleted_ids: Optional[List[Any]]) -> Dict[str, Optional[float]]:
    deleted_map: Dict[str, Optional[float]] = {}
    if not isinstance(deleted_ids, list):
        return deleted_map
    for entry in deleted_ids:
        if isinstance(entry, str) and entry.strip():
            deleted_map[entry.strip()] = None
        elif isinstance(entry, dict):
            tid = str(entry.get("id") or "").strip()
            if not tid:
                continue
            if tid in deleted_map and deleted_map[tid] is None:
                continue
            dt = stage1_mod._parse_iso_utc(entry.get("deletedAt"))
            if dt is not None:
                ts = dt.timestamp()
                prev = deleted_map.get(tid)
                deleted_map[tid] = ts if prev is None else max(prev, ts)
            else:
                deleted_map[tid] = None
    return deleted_map


def is_note_deleted(note: Dict[str, Any], deleted_map: Optional[Dict[str, Optional[float]]] = None) -> bool:
    if not isinstance(note, dict):
        return True
    if note.get("deletedAt") or note.get("deleted") is True or note.get("isDeleted") is True:
        return True
    if deleted_map:
        nid = str(note.get("id") or "").strip()
        if nid and nid in deleted_map:
            tomb_ts = deleted_map[nid]
            if tomb_ts is None:
                return True
            upd_dt = stage1_mod._parse_iso_utc(note.get("updatedAt"))
            if upd_dt is None or upd_dt.timestamp() <= tomb_ts:
                return True
    return False


def _http_json(url: str, *, method: str = "GET", payload: Optional[Dict[str, Any]] = None, timeout: float = 8.0) -> Any:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Accept": "application/json"}
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8", "replace"))


def check_storage_guard(storage_guard: Path = DEFAULT_STORAGE_GUARD) -> Dict[str, Any]:
    if storage_guard.exists():
        try:
            proc = subprocess.run(
                [str(storage_guard), "check"],
                capture_output=True,
                text=True,
                timeout=15,
            )
            if proc.returncode == 0 and proc.stdout.strip():
                parsed = json.loads(proc.stdout.strip().splitlines()[-1])
                if isinstance(parsed, dict) and "freeGiB" in parsed:
                    return parsed
        except Exception:
            pass
    usage = shutil.disk_usage("/")
    free_gib = round(usage.free / (1024 ** 3), 2)
    return {
        "severity": "low" if free_gib < 20.0 else "ok",
        "freeGiB": free_gib,
        "issues": ["low_disk"] if free_gib < 20.0 else [],
        "fallback": True,
    }


def ensure_disk_capacity(
    min_free_gb: float = 20.0,
    *,
    repair: bool = True,
    storage_guard: Path = DEFAULT_STORAGE_GUARD,
    steward_script: Path = DEFAULT_STEWARD_SCRIPT,
    runner: Callable[..., subprocess.CompletedProcess] = subprocess.run,
) -> Dict[str, Any]:
    before = check_storage_guard(storage_guard)
    free_before = float(before.get("freeGiB") or 0.0)
    severity = str(before.get("severity") or "ok").lower()
    needs_reclaim = free_before < min_free_gb or severity != "ok"
    actions: List[str] = []

    if needs_reclaim and repair:
        if steward_script.exists():
            try:
                runner(
                    [sys.executable, str(steward_script), "auto-reclaim", "--threshold-gib", str(int(min_free_gb))],
                    capture_output=True,
                    text=True,
                    timeout=120,
                )
                actions.append("spacekeeper:auto-reclaim")
            except Exception as exc:
                actions.append(f"spacekeeper:auto-reclaim:err:{exc}")
        if storage_guard.exists():
            try:
                runner(
                    [str(storage_guard), "cleanup-artifacts"],
                    capture_output=True,
                    text=True,
                    timeout=60,
                )
                actions.append("storage-guard:cleanup-artifacts")
            except Exception as exc:
                actions.append(f"storage-guard:cleanup-artifacts:err:{exc}")
        cur_free_gb = round(shutil.disk_usage("/").free / (1024 ** 3), 2)
        scanner_mod_path = steward_script.parent / "build_cache_scanner.py"
        if cur_free_gb < min_free_gb and scanner_mod_path.exists():
            try:
                if str(steward_script.parent) not in sys.path:
                    sys.path.insert(0, str(steward_script.parent))
                import build_cache_scanner  # type: ignore

                clean_res = build_cache_scanner.clean_build_caches(target_gb=min_free_gb, max_items=30)
                actions.append(f"spacekeeper:build-cache-clean:{clean_res.get('cleanedCount', 0)}")
            except Exception as exc:
                actions.append(f"spacekeeper:build-cache-clean:err:{exc}")

    after = check_storage_guard(storage_guard) if actions else before
    return {
        "ok": float(after.get("freeGiB") or 0.0) >= min_free_gb and str(after.get("severity") or "ok").lower() == "ok",
        "needsReclaim": needs_reclaim,
        "reclaimed": bool(actions),
        "actions": actions,
        "freeBeforeGiB": free_before,
        "freeAfterGiB": float(after.get("freeGiB") or free_before),
        "severity": after.get("severity"),
    }


def _extract_section_items(body: str) -> Dict[str, List[Dict[str, str]]]:
    sections: Dict[str, List[Dict[str, str]]] = {"windows": [], "mac": [], "ios": [], "other": []}
    current = "other"
    in_auto_footer = False
    for line in (body or "").splitlines():
        stripped = line.strip()
        if (
            stripped.startswith("─── 🤖 Auto FOR AI")
            or stripped.startswith("[Auto FOR AI 상태]")
            or sync_mod._is_auto_footer_item(stripped)
        ):
            if stripped.startswith("─── 🤖 Auto FOR AI"):
                in_auto_footer = True
            continue
        if in_auto_footer:
            if stripped.startswith("─"):
                in_auto_footer = False
            continue
        hm = _SECTION_HEAD_RE.match(line)
        if hm:
            current = hm.group(1).lower()
            continue
        if line.lstrip().startswith("#"):
            current = "other"
            continue
        lm = _LIST_LINE_RE.match(line)
        if not lm:
            continue
        chk, raw_text = lm.group(2), lm.group(3).strip()
        if sync_mod._NOOP_ITEM_RE.match(raw_text) or sync_mod._is_auto_footer_item(raw_text):
            if "─── 🤖 Auto FOR AI" in raw_text:
                in_auto_footer = True
            continue
        fail_match = _FAIL_TAG_RE.search(raw_text)
        if chk and chk.lower() == "x":
            st = "completed"
        elif fail_match:
            st = "failed"
        else:
            st = "pending"
        sections[current].append({"status": st, "text": raw_text})
    return sections


def _rewrite_os_status_tag(body: str, *, win_done: bool, mac_done: bool) -> str:
    tag = f"<!-- for_ai_os_status: win={'true' if win_done else 'false'}, mac={'true' if mac_done else 'false'} -->"
    if stage1_mod.OS_STATUS_TAG_RE.search(body):
        # Replace all existing tags with a single canonical status tag at the first position.
        replaced = False

        def _sub(_match: re.Match) -> str:
            nonlocal replaced
            if not replaced:
                replaced = True
                return tag
            return ""

        out = stage1_mod.OS_STATUS_TAG_RE.sub(_sub, body)
        return re.sub(r"\n{3,}", "\n\n", out).strip()
    return f"{tag}\n{body}".strip()


def apply_note_item_status(
    body: str,
    item_match: str,
    *,
    status: str = "completed",
    detail: str = "",
) -> Tuple[str, int]:
    """Update matching checklist/bullet items in a note body to completed (`- [x]`)
    or failed (`- [ ] ... [실패: ...]`), and refresh `for_ai_os_status`."""
    raw_match = re.sub(r"^(?:(?:[-*]|\d+[.)])\s+)?(?:\[[ xX]\]\s*)?", "", (item_match or "").strip())
    raw_match = _FAIL_TAG_RE.sub("", raw_match).strip()
    needle = raw_match.lower()
    if not needle:
        return body, 0
    norm_status = status.strip().lower()
    if norm_status not in ("completed", "failed", "pending"):
        raise ValueError(f"Unsupported item status: {status}")

    updated = 0
    out_lines: List[str] = []
    in_raw_block = False
    for line in (body or "").splitlines():
        if re.match(r"^\s*##\s*📝\s*원문", line):
            in_raw_block = True
        if not in_raw_block:
            lm = _LIST_LINE_RE.match(line)
            if lm and needle in lm.group(3).lower():
                prefix = lm.group(1)
                clean_text = _FAIL_TAG_RE.sub("", lm.group(3)).strip()
                if norm_status == "completed":
                    line = f"{prefix}[x] {clean_text}"
                elif norm_status == "failed":
                    err_note = f" [실패: {detail.strip()[:180]}]" if detail.strip() else " [실패]"
                    line = f"{prefix}[ ] {clean_text}{err_note}"
                else:
                    line = f"{prefix}[ ] {clean_text}"
                updated += 1
        out_lines.append(line)

    new_body = "\n".join(out_lines)
    if updated > 0:
        win_pending, mac_pending = sync_mod.pending_checkbox_sections(new_body)
        win_done = not win_pending
        mac_done = not mac_pending
        new_body = _rewrite_os_status_tag(new_body, win_done=win_done, mac_done=mac_done)
    return new_body, updated


def build_task_ledger(
    notes: List[Dict[str, Any]],
    handoffs: List[Dict[str, Any]],
    *,
    feedback_status: Optional[Dict[str, Any]] = None,
    inbox_entries: Optional[Dict[str, Dict[str, Any]]] = None,
    deleted_ids: Optional[List[Any]] = None,
    now_ms: Optional[int] = None,
) -> Dict[str, Any]:
    ts = now_ms if now_ms is not None else int(time.time() * 1000)
    active_ids = set((feedback_status or {}).get("activeNoteIds") or [])
    entries = inbox_entries or {}
    deleted_map = build_deleted_note_map(deleted_ids)

    note_records: List[Dict[str, Any]] = []
    for n in notes:
        if not isinstance(n, dict) or is_note_deleted(n, deleted_map):
            continue
        nid = str(n.get("id") or "")
        title = str(n.get("title") or "")
        body = str(n.get("body") or "")
        primary_project, related_projects = extract_note_project_metadata(n)
        urgent = sync_mod._is_urgent_note(title, body)
        dual = sync_mod.evaluate_dual_os_status(title, body)
        sections = _extract_section_items(body)
        failed_items = [it["text"] for sec in sections.values() for it in sec if it["status"] == "failed"]
        pending_mac = [it["text"] for it in sections["mac"] + sections["ios"] if it["status"] == "pending"]
        pending_win = [it["text"] for it in sections["windows"] if it["status"] == "pending"]
        inbox_entry = next((v for v in entries.values() if isinstance(v, dict) and v.get("noteId") == nid), None)

        if nid in active_ids or (inbox_entry and inbox_entry.get("status") in ("running", "queued", "in_progress")):
            overall = "running"
        elif failed_items:
            overall = "failed"
        elif dual["category"] == "both_completed":
            overall = "completed"
        else:
            overall = "pending"

        note_records.append({
            "id": nid,
            "title": title,
            "project": primary_project,
            "relatedProjects": related_projects,
            "urgent": urgent,
            "priority": -1 if urgent else (0 if dual["category"] in ("mac_todo", "windows_todo") else 1),
            "status": overall,
            "dualOsStatus": dual["category"],
            "windowsDone": dual["windowsDone"],
            "macDone": dual["macDone"],
            "pendingMacItems": pending_mac,
            "pendingWindowsItems": pending_win,
            "failedItems": failed_items,
            "updatedAt": n.get("updatedAt"),
        })

    note_records.sort(key=lambda r: (r["priority"], r["id"]))

    handoff_records: List[Dict[str, Any]] = []
    for h in handoffs:
        if not isinstance(h, dict):
            continue
        if (
            h.get("deletedAt")
            or h.get("deleted") is True
            or h.get("isDeleted") is True
            or str(h.get("status") or "").strip().lower() == "deleted"
        ):
            continue
        linked_note_id = str(h.get("noteId") or "").strip()
        if linked_note_id and linked_note_id in deleted_map:
            tomb_ts = deleted_map[linked_note_id]
            upd_dt = stage1_mod._parse_iso_utc(h.get("updatedAt"))
            if tomb_ts is None or upd_dt is None or upd_dt.timestamp() <= tomb_ts:
                continue
        title = str(h.get("title") or "")
        instr = str(h.get("instructions") or "")
        h_primary, h_related = extract_note_project_metadata({
            "title": title,
            "body": instr,
            "project": h.get("project"),
            "relatedProjects": h.get("relatedProjects") or h.get("relatedApps"),
        })
        raw_h_project = h.get("project")
        resolved_h_project = h_primary if h_primary is not None else raw_h_project
        urgent = sync_mod._is_urgent_note(title, instr)
        handoff_records.append({
            "id": h.get("id"),
            "title": title,
            "project": resolved_h_project,
            "relatedProjects": h_related,
            "targetPlatform": h.get("targetPlatform"),
            "status": h.get("status") or "pending",
            "urgent": urgent,
            "resultSummary": h.get("resultSummary"),
            "updatedAt": h.get("updatedAt"),
        })

    return {
        "schemaVersion": 1,
        "updatedAtMs": ts,
        "counts": {
            "notesTotal": len(note_records),
            "notesPending": sum(1 for r in note_records if r["status"] == "pending"),
            "notesRunning": sum(1 for r in note_records if r["status"] == "running"),
            "notesCompleted": sum(1 for r in note_records if r["status"] == "completed"),
            "notesFailed": sum(1 for r in note_records if r["status"] == "failed"),
            "handoffsPending": sum(1 for h in handoff_records if h["status"] in ("pending", "in_progress")),
        },
        "notes": note_records,
        "handoffs": handoff_records,
    }


def sync_task_ledger(
    *,
    ledger_path: Path = DEFAULT_LEDGER_PATH,
    onlychat_url: str = "http://127.0.0.1:8899",
) -> Dict[str, Any]:
    blue_token = sync_mod.discover_bluecloud_token()
    notes_resp = sync_mod.api_request("GET", "/api/user/notes-sync", blue_token) if blue_token else {}
    handoffs_resp = sync_mod.api_request("GET", "/api/for-ai/handoffs", blue_token) if blue_token else {}
    try:
        fb_status = _http_json(f"{onlychat_url}/api/forai-feedback/status", timeout=4.0)
    except Exception:
        fb_status = {}
    inbox_entries = sync_mod._load_inbox_entries() if hasattr(sync_mod, "_load_inbox_entries") else {}

    ledger = build_task_ledger(
        notes_resp.get("notes") or [],
        handoffs_resp.get("handoffs") or [],
        feedback_status=fb_status,
        inbox_entries=inbox_entries,
        deleted_ids=notes_resp.get("deletedIds") or [],
    )
    ledger_path.parent.mkdir(parents=True, exist_ok=True)
    ledger_path.write_text(json.dumps(ledger, ensure_ascii=False, indent=2), encoding="utf-8")
    return ledger


def mark_note_item_remote(
    note_id: str,
    item_match: str,
    *,
    status: str = "completed",
    detail: str = "",
    ledger_path: Path = DEFAULT_LEDGER_PATH,
) -> Dict[str, Any]:
    blue_token = sync_mod.discover_bluecloud_token()
    if not blue_token:
        raise RuntimeError("BlueCloud token not found")
    notes_resp = sync_mod.api_request("GET", "/api/user/notes-sync", blue_token)
    deleted_map = build_deleted_note_map(notes_resp.get("deletedIds") or [])
    target = next(
        (
            n
            for n in (notes_resp.get("notes") or [])
            if str(n.get("id") or "") == note_id and not is_note_deleted(n, deleted_map)
        ),
        None,
    )
    if not target:
        raise KeyError(f"Note not found: {note_id}")

    new_body, count = apply_note_item_status(str(target.get("body") or ""), item_match, status=status, detail=detail)
    if count == 0:
        return {"ok": False, "updated": 0, "reason": "no_matching_item"}

    plat = sync_mod.current_platform()
    new_body, _ = stage1_mod.rust_sanitize_note_body(new_body, writer="for_ai_auto_doctor", os_name=plat, note_id=note_id, audit=True)
    now_utc = stage1_mod._monotonic_utc_iso(target.get("updatedAt"))
    updated_note = dict(target)
    updated_note["body"] = new_body
    updated_note["updatedAt"] = now_utc
    updated_note["lastModifiedByDevice"] = socket.gethostname()
    updated_note["lastModifiedByPlatform"] = plat

    push_resp = sync_mod.api_request(
        "POST",
        "/api/user/notes-sync",
        blue_token,
        payload={
            "notes": [updated_note],
            "deletedIds": [],
            "deviceId": socket.gethostname(),
            "platform": plat,
            "updatedAt": now_utc,
        },
    )
    sync_task_ledger(ledger_path=ledger_path)
    return {"ok": True, "updated": count, "revision": push_resp.get("revision") if isinstance(push_resp, dict) else None}


def run_direct_fallback(
    prompt: str,
    *,
    cwd: Optional[Path] = None,
    agy_model: str = "gemini-4-hydrogen-medium",
    codex_model: str = "gpt-6-luna",
    timeout_s: int = 180,
    agy_bin: Path = DEFAULT_AGY_BIN,
    codex_bin: Path = DEFAULT_CODEX_BIN,
    runner: Callable[..., subprocess.CompletedProcess] = subprocess.run,
) -> Dict[str, Any]:
    """Execute an Auto For AI prompt directly via local `agy` (Antigravity) or
    `codex` CLI when AI Account Router / OnlyChat cannot route the task."""
    work_dir = str(cwd or Path.cwd())
    errors: List[str] = []

    if agy_bin.exists():
        stdin_payload = json.dumps({"event": "user", "message": {"content": prompt}}) + "\n"
        try:
            proc = runner(
                [
                    str(agy_bin),
                    "--input-format", "stream-json",
                    "--output-format", "stream-json",
                    "--model", agy_model,
                    "--effort", "medium",
                    "--settings", json.dumps({"toolPermission": "strict", "allowNonWorkspaceAccess": False}),
                ],
                input=stdin_payload,
                cwd=work_dir,
                capture_output=True,
                text=True,
                timeout=timeout_s,
            )
            result_text = ""
            for line in (proc.stdout or "").splitlines():
                try:
                    ev = json.loads(line)
                except Exception:
                    continue
                if ev.get("event") == "result" and (ev.get("result") or {}).get("status") == "SUCCESS":
                    result_text = str((ev.get("result") or {}).get("response") or "")
            if proc.returncode == 0 and result_text:
                return {"ok": True, "executor": "agy", "model": agy_model, "response": result_text}
            errors.append(f"agy(rc={proc.returncode}): {(proc.stderr or proc.stdout or '')[:240]}")
        except Exception as exc:
            errors.append(f"agy: {exc}")

    if codex_bin.exists():
        try:
            with tempfile.NamedTemporaryFile("r+", suffix=".txt", delete=False) as tf:
                out_path = tf.name
            try:
                proc = runner(
                    [
                        str(codex_bin),
                        "exec",
                        "-m", codex_model,
                        "-c", 'model_reasoning_effort="medium"',
                        "-C", work_dir,
                        "--output-last-message", out_path,
                        prompt,
                    ],
                    capture_output=True,
                    text=True,
                    timeout=timeout_s,
                )
                msg = Path(out_path).read_text(encoding="utf-8", errors="replace").strip() if Path(out_path).exists() else ""
                if proc.returncode == 0:
                    return {"ok": True, "executor": "codex", "model": codex_model, "response": msg or proc.stdout}
                errors.append(f"codex(rc={proc.returncode}): {(proc.stderr or '')[:240]}")
            finally:
                try:
                    os.unlink(out_path)
                except OSError:
                    pass
        except Exception as exc:
            errors.append(f"codex: {exc}")

    return {"ok": False, "executor": None, "errors": errors}


def run_health_check(
    *,
    repair: bool = True,
    min_free_gb: float = 20.0,
    router_url: str = "http://127.0.0.1:18880",
    onlychat_url: str = "http://127.0.0.1:8899",
    ledger_path: Path = DEFAULT_LEDGER_PATH,
) -> Dict[str, Any]:
    disk = ensure_disk_capacity(min_free_gb=min_free_gb, repair=repair)

    router_ok = False
    router_active = None
    router_available_count = 0
    try:
        accounts_data = _http_json(f"{router_url}/api/accounts", timeout=6.0)
        aa = accounts_data.get("activeAccount") or {}
        router_active = {"id": aa.get("id"), "model": aa.get("model"), "effort": aa.get("reasoningEffort")}
        avail = [a for a in (accounts_data.get("accounts") or []) if (a.get("health") or {}).get("requestState") == "available"]
        router_available_count = len(avail)
        router_ok = router_available_count > 0
    except Exception as exc:
        router_active = {"error": str(exc)}

    onlychat_ok = False
    onlychat_state = None
    probe_result = None
    try:
        oc = _http_json(f"{onlychat_url}/api/status", timeout=6.0)
        at = oc.get("activeTier") or {}
        onlychat_state = (at.get("providerReady") or {}).get("state")
        if repair and (not at or onlychat_state in ("provider_failure", "network_unavailable", None)):
            probe_result = _http_json(f"{onlychat_url}/api/account-router/probe", method="POST", payload={}, timeout=30.0)
            oc = _http_json(f"{onlychat_url}/api/status", timeout=6.0)
            at = oc.get("activeTier") or {}
            onlychat_state = (at.get("providerReady") or {}).get("state")
        onlychat_ok = onlychat_state == "connected"
    except Exception as exc:
        onlychat_state = f"error:{exc}"

    try:
        fb = _http_json(f"{onlychat_url}/api/forai-feedback/status", timeout=6.0)
    except Exception as exc:
        fb = {"ok": False, "error": str(exc)}

    try:
        ledger = sync_task_ledger(ledger_path=ledger_path, onlychat_url=onlychat_url)
        ledger_summary = ledger.get("counts")
    except Exception as exc:
        ledger_summary = {"error": str(exc)}

    return {
        "ok": disk["ok"] and router_ok and onlychat_ok,
        "disk": disk,
        "router": {"ok": router_ok, "active": router_active, "availableCount": router_available_count},
        "onlychat": {"ok": onlychat_ok, "state": onlychat_state, "probe": probe_result},
        "feedback": fb,
        "ledger": ledger_summary,
        "fallbackNeeded": not (router_ok and onlychat_ok),
    }


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Auto For AI Doctor, Space Keeper & Task Ledger CLI")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_chk = sub.add_parser("check", help="Check disk/Router/OnlyChat/ForAI and auto-repair if requested")
    p_chk.add_argument("--repair", action="store_true")
    p_chk.add_argument("--min-free-gb", type=float, default=20.0)

    sub.add_parser("ledger", help="Sync and display data-driven task ledger")

    p_mark = sub.add_parser("mark-item", help="Mark a note item completed or failed in BlueCloud + ledger")
    p_mark.add_argument("note_id")
    p_mark.add_argument("--match", required=True)
    p_mark.add_argument("--status", choices=["completed", "failed", "pending"], required=True)
    p_mark.add_argument("--detail", default="")

    p_fb = sub.add_parser("run-fallback", help="Run prompt directly via agy/codex CLI fallback")
    p_fb.add_argument("--prompt", required=True)
    p_fb.add_argument("--agy-model", default="gemini-4-hydrogen-medium")
    p_fb.add_argument("--codex-model", default="gpt-6-luna")

    args = parser.parse_args(argv)
    if args.cmd == "check":
        res = run_health_check(repair=args.repair, min_free_gb=args.min_free_gb)
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res["ok"] else 1
    if args.cmd == "ledger":
        res = sync_task_ledger()
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "mark-item":
        res = mark_note_item_remote(args.note_id, args.match, status=args.status, detail=args.detail)
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1
    if args.cmd == "run-fallback":
        res = run_direct_fallback(args.prompt, agy_model=args.agy_model, codex_model=args.codex_model)
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
