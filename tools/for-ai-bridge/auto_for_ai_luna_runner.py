#!/usr/bin/env python3
"""Continuous Auto FOR AI runner powered by Codex (Luna GPT Med) and integrated with Atlas Hub."""

from __future__ import annotations

import argparse
import json
import os
import re
import signal
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import auto_for_ai_mcp as mcp_mod  # noqa: E402
import auto_for_ai_state as state_mod  # noqa: E402

SUPPORT_DIR = Path.home() / "Library" / "Application Support" / "For_AI"
STATE_FILE = SUPPORT_DIR / "luna-runner-state.json"
LOG_FILE = SUPPORT_DIR / "luna-runner.log"
STOP_FILE = SUPPORT_DIR / "luna-runner.stop"
HANDOFF_PENDING_DIR = SUPPORT_DIR / "handoff-inbox" / "pending"
DEFAULT_CODEX_BIN = "/opt/homebrew/bin/codex" if os.path.exists("/opt/homebrew/bin/codex") else "codex"

DEFAULT_MODEL = "gpt-5.6-luna"
DEFAULT_EFFORT = "medium"

_METADATA_PREFIXES = (
    "───",
    "──",
    "상태:",
    "모델/실행:",
    "비고:",
    "[ ]",
)


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _is_pid_alive(pid: Optional[int]) -> bool:
    if not pid or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def _read_runner_state() -> Dict[str, Any]:
    if not STATE_FILE.exists():
        return {
            "running": False,
            "pid": None,
            "model": DEFAULT_MODEL,
            "effort": DEFAULT_EFFORT,
            "completedCount": 0,
            "failedCount": 0,
            "skippedCount": 0,
        }
    try:
        data = json.loads(STATE_FILE.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            return data
    except Exception:
        pass
    return {"running": False, "pid": None}


def _write_runner_state(state: Dict[str, Any]) -> None:
    SUPPORT_DIR.mkdir(parents=True, exist_ok=True)
    tmp = STATE_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, STATE_FILE)


def _append_log(line: str) -> None:
    SUPPORT_DIR.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with LOG_FILE.open("a", encoding="utf-8") as fh:
        fh.write(f"[{stamp}] {line}\n")


def _is_actionable_mac_item(text: str) -> bool:
    s = (text or "").strip()
    if not s or s == "[ ]":
        return False
    unboxed = re.sub(r"^(?:(?:[-*]|\d+[.)])\s+)?(?:\[[ xX]\]\s*)?", "", s).strip()
    if not unboxed:
        return False
    if any(unboxed.startswith(prefix) for prefix in _METADATA_PREFIXES):
        return False
    if (
        unboxed.startswith("[Auto FOR AI 상태]")
        or re.match(r"^(?:상태|모델/실행|비고|마지막\s*업데이트|처리\s*시각)\s*:", unboxed)
    ):
        return False
    if "[실패:" in unboxed or "[Mac 건너뜀" in unboxed or "[완료" in unboxed:
        return False
    return True


def _is_actionable_handoff(h: Dict[str, Any]) -> bool:
    title = str(h.get("title") or "")
    if title.startswith("[Auto Parity]") and not h.get("attachments"):
        return False
    return str(h.get("status") or "pending") == "pending"


def _load_handoff_body(handoff_id: str) -> Optional[Dict[str, Any]]:
    path = HANDOFF_PENDING_DIR / f"{handoff_id}.json"
    if not path.exists():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except Exception:
        return None


def pick_next_slice(
    collected: Dict[str, Any],
    attempted_keys: Optional[set[str]] = None,
) -> Optional[Dict[str, Any]]:
    attempted = attempted_keys or set()
    for task in collected.get("tasks") or []:
        note_id = str(task.get("noteId") or "")
        for item in task.get("pendingMacItems") or []:
            if not _is_actionable_mac_item(item):
                continue
            key = f"note:{note_id}:{item[:120]}"
            if key in attempted:
                continue
            return {
                "kind": "note_item",
                "key": key,
                "noteId": note_id,
                "title": task.get("title") or note_id,
                "project": task.get("project") or "",
                "item": item,
                "task": task,
            }

    for h in collected.get("handoffs") or []:
        hid = str(h.get("id") or "")
        if not hid or not _is_actionable_handoff(h):
            continue
        key = f"handoff:{hid}"
        if key in attempted:
            continue
        full = _load_handoff_body(hid) or h
        if full.get("title", "").startswith("[Auto Parity]") and not full.get("attachments"):
            continue
        return {
            "kind": "handoff",
            "key": key,
            "handoffId": hid,
            "title": full.get("title") or hid,
            "project": full.get("project") or "general",
            "instructions": full.get("instructions") or "",
            "handoff": full,
        }
    return None


def build_codex_slice_prompt(slice_item: Dict[str, Any], model: str, effort: str) -> str:
    handoff_cli = str(SCRIPT_DIR / "for_ai_handoff.py")
    common_rules = (
        f"You are executing ONE single Auto FOR AI slice using Codex ({model}, reasoning effort={effort}).\n"
        "Follow these strict rules:\n"
        "1. Do ONLY this single slice cleanly in the canonical Mac/iOS repository.\n"
        "2. Run focused unit tests / analyzer / build verification after editing.\n"
        "3. Never kill or disrupt running /Applications/Focus Fence.app.\n"
        "4. Never force-complete winpc SSH-blocked [Auto Parity] handoffs without attachments.\n"
        "5. Never bypass wake_lock_enabled / auto_timer_enabled invariants in Pomodoro.\n"
        "6. Commit ONLY your modified files via `~/.codex/bin/agent-coord commit-slice` if appropriate and clean (do not sweep unrelated dirty files from other sessions).\n"
        "7. Update the source of truth immediately upon verification:\n"
        "   - For note items: call `auto_for_ai_mark_item(noteId=..., matchText=..., status='completed'|'failed', detail=...)`.\n"
        f"   - For handoffs: run `python3 {handoff_cli} handoff complete <handoff_id> --status completed --summary \"...\"`.\n"
        "8. Do NOT spawn another Antigravity or Codex child loop inside this session; finish cleanly after this 1 slice.\n"
    )
    if slice_item["kind"] == "note_item":
        task = slice_item["task"]
        body_excerpt = str(task.get("body") or "")[:3500]
        return (
            f"{common_rules}\n"
            f"Target Note ID: {slice_item['noteId']}\n"
            f"Title: {slice_item['title']}\n"
            f"Project: {slice_item['project']}\n"
            f"Target Mac/iOS Checklist Item (complete ONLY this item):\n"
            f"- [ ] {slice_item['item']}\n\n"
            f"If blocked on missing hardware/device/Windows-only dependency, call auto_for_ai_mark_item with status='failed' and detail='[Mac 건너뜀 YYYY-MM-DD] <reason>'.\n\n"
            f"Note Context Excerpt:\n{body_excerpt}\n"
        )
    return (
        f"{common_rules}\n"
        f"Target Handoff ID: {slice_item['handoffId']}\n"
        f"Title: {slice_item['title']}\n"
        f"Project: {slice_item['project']}\n\n"
        f"Handoff Instructions:\n{slice_item['instructions']}\n"
    )


def run_one_slice(
    model: str,
    effort: str,
    *,
    project: str = "",
    timeout_seconds: int = 900,
    attempted_keys: Optional[set[str]] = None,
) -> Tuple[str, Optional[Dict[str, Any]]]:
    pause_state = state_mod.read_auto_for_ai_state()
    if pause_state.get("paused"):
        return ("paused", None)

    collected = mcp_mod._collect_agent_tasks(project_filter=project, limit=15, include_body=True)
    slice_item = pick_next_slice(collected, attempted_keys=attempted_keys)
    if not slice_item:
        return ("empty", None)

    prompt = build_codex_slice_prompt(slice_item, model, effort)
    cmd = [
        DEFAULT_CODEX_BIN,
        "exec",
        "-s",
        "danger-full-access",
        "--skip-git-repo-check",
        "-m",
        model,
        "-c",
        f'model_reasoning_effort="{effort}"',
        "--",
        prompt,
    ]
    _append_log(f"START slice [{slice_item['kind']}] {slice_item['title']} (model={model}, effort={effort})")
    default_cwd = os.environ.get("FOR_AI_WORKDIR") or str(Path.home())
    proc = subprocess.run(
        cmd,
        cwd=default_cwd,
        capture_output=True,
        text=True,
        timeout=timeout_seconds,
    )
    out_tail = "\n".join((proc.stdout or "").splitlines()[-12:])
    err_tail = "\n".join((proc.stderr or "").splitlines()[-6:])
    _append_log(
        f"END slice exit={proc.returncode} [{slice_item['title']}]\n"
        + (f"stdout_tail:\n{out_tail}\n" if out_tail else "")
        + (f"stderr_tail:\n{err_tail}\n" if err_tail else "")
    )
    return ("ok" if proc.returncode == 0 else "failed", slice_item)


def cmd_configure(args: argparse.Namespace) -> int:
    cfg = state_mod.update_auto_for_ai_config(
        {
            "executionMode": "agent",
            "agentRunner": "codex",
            "defaultModel": args.model,
            "defaultDifficulty": args.effort,
            "difficultyTiers": {
                args.effort: {"model": args.model, "provider": "codex"}
            },
        },
        actor="atlas-hub-luna-runner",
    )
    print(json.dumps({"ok": True, "config": cfg}, ensure_ascii=False, indent=2))
    return 0


def cmd_status(_args: argparse.Namespace) -> int:
    state = _read_runner_state()
    pid = state.get("pid")
    alive = bool(state.get("running")) and _is_pid_alive(pid)
    if state.get("running") and not alive:
        state["running"] = False
        _write_runner_state(state)

    cfg = state_mod.read_auto_for_ai_config()
    pause_state = state_mod.read_auto_for_ai_state()
    pending_notes = 0
    pending_handoffs = 0
    try:
        collected = mcp_mod._collect_agent_tasks(limit=10, include_body=False)
        counts = collected.get("counts") or {}
        pending_notes = int(counts.get("notesPending") or 0)
        pending_handoffs = int(counts.get("handoffsPending") or 0)
    except Exception:
        pass

    log_tail = ""
    if LOG_FILE.exists():
        lines = LOG_FILE.read_text(encoding="utf-8", errors="replace").splitlines()
        log_tail = "\n".join(lines[-30:])

    payload = {
        "ok": True,
        "running": alive,
        "pid": pid if alive else None,
        "paused": bool(pause_state.get("paused")),
        "model": state.get("model") or cfg.get("defaultModel") or DEFAULT_MODEL,
        "effort": state.get("effort") or cfg.get("defaultDifficulty") or DEFAULT_EFFORT,
        "agentRunner": cfg.get("agentRunner"),
        "currentTitle": state.get("currentTitle") or "",
        "currentKind": state.get("currentKind") or "",
        "completedCount": int(state.get("completedCount") or 0),
        "failedCount": int(state.get("failedCount") or 0),
        "lastStatus": state.get("lastStatus") or "idle",
        "updatedAt": state.get("updatedAt") or "",
        "pendingNotes": pending_notes,
        "pendingHandoffs": pending_handoffs,
        "logFile": str(LOG_FILE),
        "logTail": log_tail,
    }
    print(json.dumps(payload, ensure_ascii=False, indent=2))
    return 0


def cmd_stop(_args: argparse.Namespace) -> int:
    SUPPORT_DIR.mkdir(parents=True, exist_ok=True)
    STOP_FILE.write_text(_now_iso() + "\n", encoding="utf-8")
    state = _read_runner_state()
    pid = state.get("pid")
    if _is_pid_alive(pid):
        try:
            os.kill(int(pid), signal.SIGTERM)
        except OSError:
            pass
    state["running"] = False
    state["lastStatus"] = "stopped"
    state["updatedAt"] = _now_iso()
    _write_runner_state(state)
    _append_log("STOP requested")
    print(json.dumps({"ok": True, "stopped": True}, ensure_ascii=False))
    return 0


def cmd_start(args: argparse.Namespace) -> int:
    state_mod.update_auto_for_ai_config(
        {
            "executionMode": "agent",
            "agentRunner": "codex",
            "defaultModel": args.model,
            "defaultDifficulty": args.effort,
            "difficultyTiers": {
                args.effort: {"model": args.model, "provider": "codex"}
            },
        },
        actor="atlas-hub-luna-runner",
    )
    if args.background:
        existing = _read_runner_state()
        if existing.get("running") and _is_pid_alive(existing.get("pid")):
            print(json.dumps({"ok": True, "alreadyRunning": True, "pid": existing.get("pid")}))
            return 0
        if STOP_FILE.exists():
            STOP_FILE.unlink()
        cmd = [
            sys.executable,
            str(Path(__file__).resolve()),
            "start",
            "--model",
            args.model,
            "--effort",
            args.effort,
            "--timeout-seconds",
            str(args.timeout_seconds),
            "--max-slices",
            str(args.max_slices),
        ]
        if args.project:
            cmd.extend(["--project", args.project])
        if args.once:
            cmd.append("--once")
        SUPPORT_DIR.mkdir(parents=True, exist_ok=True)
        out_fh = LOG_FILE.open("a", encoding="utf-8")
        default_cwd = os.environ.get("FOR_AI_WORKDIR") or str(Path.home())
        proc = subprocess.Popen(
            cmd,
            cwd=default_cwd,
            stdout=out_fh,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        print(json.dumps({"ok": True, "started": True, "pid": proc.pid, "model": args.model, "effort": args.effort}))
        return 0

    if STOP_FILE.exists():
        STOP_FILE.unlink()

    state = {
        "running": True,
        "pid": os.getpid(),
        "model": args.model,
        "effort": args.effort,
        "currentTitle": "",
        "currentKind": "",
        "completedCount": 0,
        "failedCount": 0,
        "lastStatus": "starting",
        "updatedAt": _now_iso(),
    }
    _write_runner_state(state)
    _append_log(f"RUNNER started pid={os.getpid()} model={args.model} effort={args.effort} once={args.once}")

    attempted: set[str] = set()
    slices = 0
    try:
        while True:
            if STOP_FILE.exists():
                state["lastStatus"] = "stopped"
                break
            if args.max_slices > 0 and slices >= args.max_slices:
                state["lastStatus"] = "max_slices_reached"
                break

            collected = mcp_mod._collect_agent_tasks(project_filter=args.project or "", limit=15, include_body=True)
            preview = pick_next_slice(collected, attempted_keys=attempted)
            if not preview:
                state["lastStatus"] = "queue_empty"
                _append_log("Queue has no remaining unblocked Mac/iOS slices. Stopping.")
                break

            state["currentTitle"] = preview["title"]
            state["currentKind"] = preview["kind"]
            state["lastStatus"] = "running_slice"
            state["updatedAt"] = _now_iso()
            _write_runner_state(state)

            attempted.add(preview["key"])
            try:
                status, _ = run_one_slice(
                    args.model,
                    args.effort,
                    project=args.project or "",
                    timeout_seconds=args.timeout_seconds,
                    attempted_keys=attempted - {preview["key"]},
                )
            except subprocess.TimeoutExpired:
                status = "timeout"
                _append_log(f"TIMEOUT slice [{preview['title']}]")
            except Exception as exc:
                status = "error"
                _append_log(f"ERROR slice [{preview['title']}]: {exc}")

            slices += 1
            if status == "ok":
                state["completedCount"] = int(state.get("completedCount") or 0) + 1
                state["lastStatus"] = "slice_ok"
            elif status == "paused":
                state["lastStatus"] = "paused"
                break
            else:
                state["failedCount"] = int(state.get("failedCount") or 0) + 1
                state["lastStatus"] = f"slice_{status}"

            state["currentTitle"] = ""
            state["currentKind"] = ""
            state["updatedAt"] = _now_iso()
            _write_runner_state(state)

            if args.once:
                break
            time.sleep(2)
    finally:
        state["running"] = False
        state["pid"] = None
        state["updatedAt"] = _now_iso()
        _write_runner_state(state)
        _append_log(f"RUNNER exited status={state['lastStatus']}")

    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Auto FOR AI continuous runner via Codex (Luna GPT Med)")
    sub = parser.add_subparsers(dest="command", required=True)

    p_start = sub.add_parser("start", help="Start Auto FOR AI Luna runner")
    p_start.add_argument("--model", default=DEFAULT_MODEL)
    p_start.add_argument("--effort", default=DEFAULT_EFFORT, choices=["low", "medium", "high", "xhigh"])
    p_start.add_argument("--project", default="")
    p_start.add_argument("--timeout-seconds", type=int, default=900)
    p_start.add_argument("--max-slices", type=int, default=20)
    p_start.add_argument("--once", action="store_true")
    p_start.add_argument("--background", action="store_true")

    sub.add_parser("stop", help="Stop running Auto FOR AI Luna runner")
    sub.add_parser("status", help="Show runner & queue status as JSON")

    p_cfg = sub.add_parser("configure", help="Persist Auto FOR AI Codex Luna config")
    p_cfg.add_argument("--model", default=DEFAULT_MODEL)
    p_cfg.add_argument("--effort", default=DEFAULT_EFFORT, choices=["low", "medium", "high", "xhigh"])

    args = parser.parse_args()
    if args.command == "start":
        return cmd_start(args)
    if args.command == "stop":
        return cmd_stop(args)
    if args.command == "status":
        return cmd_status(args)
    if args.command == "configure":
        return cmd_configure(args)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
