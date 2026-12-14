#!/usr/bin/env python3
"""
Cross-platform CLI bridge for FOR AI note sync, up-to-5 GiB file attachments,
and cross-device AI agent handoffs (Windows <-> Mac).

Never logs or prints secrets/tokens. Uses pure Python standard library + optional
`gdrive` CLI (for files > 3 MiB up to 5 GiB in `For_AI_Shared_Vault`).
"""

import argparse
import base64
import hashlib
import json
import mimetypes
import os
import platform
import plistlib
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path
from typing import Any, Dict, List, Optional

API_BASE = os.environ.get("FOR_AI_API_BASE", "https://brainwire-f2gf.onrender.com").rstrip("/")
MAX_ATTACHMENT_BYTES = 5 * 1024 * 1024 * 1024  # 5 GiB
SMALL_BLOB_MAX_BYTES = 3 * 1024 * 1024  # 3 MiB
VAULT_FOLDER_NAME = "For_AI_Shared_Vault"


def current_platform() -> str:
    sys_name = platform.system().lower()
    if "windows" in sys_name:
        return "windows"
    if "darwin" in sys_name or "mac" in sys_name:
        return "mac"
    return sys_name or "unknown"


def resolve_gdrive_bin() -> Optional[str]:
    return shutil.which("gdrive") or shutil.which("gdrive.cmd") or shutil.which("gdrive.exe")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(4 * 1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def discover_bluecloud_token() -> str:
    env_tok = os.environ.get("FOR_AI_BLUECLOUD_TOKEN", "").strip()
    if env_tok:
        return env_tok

    candidates_json = [
        Path.home() / "Library/Application Support/For_AI/bluecloud_token.json",
        Path.home() / "AppData/Roaming/com.rogan/memo_squares/shared_preferences.json",
        Path.home() / "AppData/Roaming/com.example/memo_squares/shared_preferences.json",
        Path.home() / "AppData/Roaming/com.example/app_delete_assistant/shared_preferences.json",
        Path.home() / "Library/Application Support/com.rogan.memosquare/shared_preferences.json",
        Path.home() / "Library/Application Support/com.example.app_delete_assistant/shared_preferences.json",
        Path.home() / "Library/Application Support/com.example/app_delete_assistant/shared_preferences.json",
    ]
    for p in candidates_json:
        if p.exists():
            try:
                data = json.loads(p.read_text(encoding="utf-8"))
                tok = (data.get("flutter.bluecloud_token") or data.get("bluecloud_token") or "").strip()
                if tok:
                    return tok
            except Exception:
                pass

    candidates_plist = [
        Path.home() / "Library/Containers/com.rogan.memosquare/Data/Library/Preferences/com.rogan.memosquare.plist",
        Path.home() / "Library/Preferences/com.rogan.memosquare.plist",
        Path.home() / "Library/Containers/com.example.appDeleteAssistant/Data/Library/Preferences/com.example.appDeleteAssistant.plist",
        Path.home() / "Library/Containers/com.example.appDeleteAssistant/Data/Library/Preferences/com.example.app_delete_assistant.plist",
        Path.home() / "Library/Preferences/com.example.appDeleteAssistant.plist",
        Path.home() / "Library/Preferences/com.example.app_delete_assistant.plist",
    ]
    for p in candidates_plist:
        if p.exists():
            try:
                with p.open("rb") as f:
                    data = plistlib.load(f)
                tok = str(data.get("flutter.bluecloud_token") or data.get("bluecloud_token") or "").strip()
                if tok:
                    # Mirror privately (0600) outside TCC-sandboxed Containers for LaunchAgent watchers.
                    tmp_path = None
                    try:
                        mirror = Path.home() / "Library/Application Support/For_AI/bluecloud_token.json"
                        mirror.parent.mkdir(parents=True, exist_ok=True)
                        fd, tmp_name = tempfile.mkstemp(
                            prefix=".bluecloud_token.", suffix=".tmp", dir=str(mirror.parent)
                        )
                        tmp_path = Path(tmp_name)
                        with os.fdopen(fd, "w", encoding="utf-8") as stream:
                            os.fchmod(stream.fileno(), 0o600)
                            json.dump({"bluecloud_token": tok}, stream)
                            stream.flush()
                            os.fsync(stream.fileno())
                        os.replace(tmp_path, mirror)
                        os.chmod(mirror, 0o600)
                    except Exception:
                        pass
                    finally:
                        if tmp_path is not None:
                            tmp_path.unlink(missing_ok=True)
                    return tok
            except Exception:
                pass

    raise RuntimeError(
        "Blue Cloud 인증 토큰을 찾지 못했습니다. FOR AI 앱에서 Blue Cloud 로그인을 완료하거나 FOR_AI_BLUECLOUD_TOKEN 환경 변수를 설정하세요."
    )


def api_request(
    method: str,
    path: str,
    token: str,
    payload: Optional[Dict[str, Any]] = None,
    timeout: int = 45,
) -> Dict[str, Any]:
    url = f"{API_BASE}{path}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    ua = (
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        if current_platform() == "windows"
        else "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    )
    headers = {
        "Authorization": f"Bearer {token}",
        "User-Agent": ua,
        "Accept": "application/json",
        "X-Cloud-App": "for-ai",
    }
    if data is not None:
        headers["Content-Type"] = "application/json"
    is_retryable = method.upper() == "GET" or (method.upper() == "POST" and path == "/api/user/notes-sync")
    max_attempts = 3 if is_retryable else 1
    req_timeout = max(25, int(timeout))
    for attempt in range(max_attempts):
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=req_timeout) as resp:
                raw = resp.read().decode("utf-8")
                return json.loads(raw) if raw else {"ok": True}
        except urllib.error.HTTPError as e:
            err_raw = e.read().decode("utf-8", "replace")
            if is_retryable and e.code in (502, 503, 504) and attempt + 1 < max_attempts:
                time.sleep(2 * (attempt + 1))
                continue
            try:
                err_json = json.loads(err_raw)
                msg = err_json.get("message") or err_json.get("error") or err_raw
            except Exception:
                msg = err_raw
            raise RuntimeError(f"HTTP {e.code} ({path}): {msg}")
        except (TimeoutError, socket.timeout, urllib.error.URLError, OSError) as e:
            if is_retryable and attempt + 1 < max_attempts:
                time.sleep(2 * (attempt + 1))
                continue
            raise RuntimeError(f"Network error ({path}): {e}")


def parse_gdrive_output(text: str) -> Any:
    raw = (text or "").strip()
    if not raw:
        raise RuntimeError("Empty output from `gdrive` CLI")
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        idx_arr = raw.find("[")
        idx_obj = raw.find("{")
        candidates = [i for i in (idx_arr, idx_obj) if i >= 0]
        if candidates:
            try:
                return json.loads(raw[min(candidates) :])
            except json.JSONDecodeError:
                pass
        # Fallback for plain-text gdrive CLI lines like:
        #   Uploaded: filename.zip (ID: 1e0Qv-rSx4AOBh60mij0bN_F3dp1QgUz5)
        import re
        match = re.search(r"\(ID:\s*([A-Za-z0-9_-]{10,})\)", raw)
        if match:
            return {"id": match.group(1)}
        raise RuntimeError(f"Unexpected `gdrive` output: {raw[:240]}")


def extract_gdrive_id(obj: Any) -> str:
    if isinstance(obj, list) and obj:
        obj = obj[0]
    if isinstance(obj, dict):
        for key in ("id", "fileId", "file_id"):
            val = obj.get(key)
            if val:
                return str(val)
    raise RuntimeError(f"`gdrive` output missing file ID: {obj!r}")


def ensure_gdrive_vault_folder() -> str:
    gdrive = resolve_gdrive_bin()
    if not gdrive:
        raise RuntimeError("`gdrive` CLI를 찾을 수 없습니다.")
    search_res = subprocess.run(
        [
            gdrive,
            "readonly",
            "search",
            "--name-exact",
            VAULT_FOLDER_NAME,
            "--type",
            "folder",
            "--json",
        ],
        capture_output=True,
        text=True,
        encoding="utf-8",
    )
    if search_res.returncode == 0 and search_res.stdout.strip():
        try:
            items = parse_gdrive_output(search_res.stdout)
            if isinstance(items, list) and items:
                return extract_gdrive_id(items)
        except Exception:
            pass

    mk_res = subprocess.run(
        [gdrive, "mutate", "mkdir", VAULT_FOLDER_NAME, "--json"],
        capture_output=True,
        text=True,
        encoding="utf-8",
    )
    if mk_res.returncode != 0:
        raise RuntimeError(f"Google Drive 폴더 생성 실패: {mk_res.stderr or mk_res.stdout}")
    created = parse_gdrive_output(mk_res.stdout)
    return extract_gdrive_id(created)


def upload_via_gdrive(file_path: Path, file_sha: str, size_bytes: int, mime_type: str) -> Dict[str, Any]:
    gdrive = resolve_gdrive_bin()
    if not gdrive:
        raise RuntimeError(
            "3 MiB 초과 대용량 파일(최대 5 GiB)을 CLI로 업로드하려면 `gdrive` CLI가 필요합니다."
        )
    folder_id = ensure_gdrive_vault_folder()
    up_res = subprocess.run(
        [
            gdrive,
            "mutate",
            "upload",
            str(file_path),
            "--parent",
            folder_id,
            "--json",
        ],
        capture_output=True,
        text=True,
        encoding="utf-8",
    )
    if up_res.returncode != 0:
        raise RuntimeError(f"Google Drive 업로드 실패: {up_res.stderr or up_res.stdout}")
    uploaded = parse_gdrive_output(up_res.stdout)
    if isinstance(uploaded, list) and uploaded:
        uploaded = uploaded[0]
    drive_file_id = extract_gdrive_id(uploaded)
    web_url = uploaded.get("webViewLink") if isinstance(uploaded, dict) else None
    return {
        "id": f"att_{uuid.uuid4().hex[:16]}",
        "name": file_path.name,
        "sizeBytes": size_bytes,
        "mimeType": mime_type,
        "sha256": file_sha,
        "storage": "gdrive",
        "driveFileId": drive_file_id,
        "driveFolderId": folder_id,
        "driveWebUrl": web_url or f"https://drive.google.com/file/d/{drive_file_id}/view",
        "status": "uploaded",
    }


def upload_via_small_blob(token: str, file_path: Path, file_sha: str, size_bytes: int, mime_type: str) -> Dict[str, Any]:
    raw_bytes = file_path.read_bytes()
    resp = api_request(
        "POST",
        "/api/for-ai/blobs",
        token,
        payload={
            "fileName": file_path.name,
            "mimeType": mime_type,
            "dataBase64": base64.b64encode(raw_bytes).decode("ascii"),
            "sha256": file_sha,
        },
        timeout=60,
    )
    return {
        "id": f"att_{uuid.uuid4().hex[:16]}",
        "name": file_path.name,
        "sizeBytes": size_bytes,
        "mimeType": mime_type,
        "sha256": file_sha,
        "storage": "bluecloud_blob",
        "blobId": resp["blobId"],
        "status": "uploaded",
    }


def upload_attachment(token: str, file_path_str: str, storage_pref: str = "auto") -> Dict[str, Any]:
    path = Path(file_path_str).expanduser().resolve()
    if not path.is_file():
        raise FileNotFoundError(f"첨부 파일을 찾을 수 없습니다: {path}")
    size_bytes = path.stat().st_size
    if size_bytes > MAX_ATTACHMENT_BYTES:
        raise ValueError(f"파일 크기({size_bytes} B)가 5 GiB({MAX_ATTACHMENT_BYTES} B) 한도를 초과합니다.")

    mime_type, _ = mimetypes.guess_type(path.name)
    mime_type = mime_type or "application/octet-stream"
    file_sha = sha256_file(path)

    if storage_pref == "bluecloud_blob":
        if size_bytes > SMALL_BLOB_MAX_BYTES:
            raise ValueError("3 MiB를 초과하는 파일은 `gdrive` 스토리지를 사용해야 합니다.")
        return upload_via_small_blob(token, path, file_sha, size_bytes, mime_type)

    if storage_pref == "gdrive" or size_bytes > SMALL_BLOB_MAX_BYTES:
        return upload_via_gdrive(path, file_sha, size_bytes, mime_type)

    # auto <= 3 MiB: prefer gdrive if available so AI agents & Drive Explorer see it,
    # otherwise seamlessly fall back to Blue Cloud /api/for-ai/blobs.
    if resolve_gdrive_bin():
        try:
            return upload_via_gdrive(path, file_sha, size_bytes, mime_type)
        except Exception as exc:
            print(
                f"WARN: Google Drive upload failed ({exc}); falling back to Blue Cloud small blob.",
                file=sys.stderr,
            )
    return upload_via_small_blob(token, path, file_sha, size_bytes, mime_type)


def download_attachment(token: str, att: Dict[str, Any], out_dir: Path) -> Path:
    out_dir.mkdir(parents=True, exist_ok=True)
    name = att.get("name") or "attachment.bin"
    dest = out_dir / name
    part = out_dir / f"{name}.part"
    if part.exists():
        part.unlink()

    storage = att.get("storage")
    if storage == "gdrive" and att.get("driveFileId"):
        gdrive = resolve_gdrive_bin()
        if not gdrive:
            raise RuntimeError("Google Drive 첨부 파일을 받으려면 `gdrive` CLI가 필요합니다.")
        res = subprocess.run(
            [gdrive, "readonly", "download", str(att["driveFileId"]), "--out", str(part)],
            capture_output=True,
            text=True,
            encoding="utf-8",
        )
        if res.returncode != 0:
            raise RuntimeError(f"Google Drive 다운로드 실패: {res.stderr or res.stdout}")
    elif storage == "bluecloud_blob" and att.get("blobId"):
        url = f"{API_BASE}/api/for-ai/blobs/{att['blobId']}?raw=1"
        req = urllib.request.Request(
            url,
            headers={"Authorization": f"Bearer {token}", "X-Cloud-App": "for-ai"},
        )
        with urllib.request.urlopen(req, timeout=60) as resp, part.open("wb") as f:
            shutil.copyfileobj(resp, f)
    else:
        raise RuntimeError(f"지원되지 않거나 아직 업로드되지 않은 첨부 항목입니다: {name}")

    expected_sha = (att.get("sha256") or "").strip().lower()
    if expected_sha:
        actual_sha = sha256_file(part).lower()
        if actual_sha != expected_sha:
            part.unlink(missing_ok=True)
            raise RuntimeError(f"SHA-256 불일치 ({name}): expected={expected_sha} actual={actual_sha}")

    if dest.exists():
        dest.unlink()
    part.rename(dest)
    return dest


def notify_agent_mailbox(handoff: Dict[str, Any]) -> Optional[str]:
    mailbox_script = Path(r"C:\Users\delig\.gemini\config\skills\agent-mailbox\scripts\agent_mailbox.py")
    if not mailbox_script.exists():
        alt = Path.home() / ".gemini/config/skills/agent-mailbox/scripts/agent_mailbox.py"
        if alt.exists():
            mailbox_script = alt
        else:
            return None

    att_lines = "\n".join(
        f"- {a.get('name')} ({a.get('sizeBytes')} B, {a.get('storage')}, driveFileId={a.get('driveFileId', '-')}, sha256={a.get('sha256', '-')})"
        for a in handoff.get("attachments", [])
    )
    msg = (
        f"[For AI Handoff #{handoff['id']}] {handoff['title']}\n"
        f"Project: {handoff.get('project')} | Route: {handoff.get('sourcePlatform')} -> {handoff.get('targetPlatform')}\n\n"
        f"{handoff.get('instructions', '')}"
    )
    if att_lines:
        msg += f"\n\nAttachments:\n{att_lines}"

    cmd = [
        sys.executable,
        str(mailbox_script),
        "send",
        "--topic",
        f"For AI Handoff: {handoff['title']}",
        "--message",
        msg,
        "--action-items",
        f"Run `python for_ai_handoff.py handoff pull {handoff['id']}` or open For AI -> 전달함",
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8")
    return (res.stdout or res.stderr).strip()


def cmd_notes_list(args: argparse.Namespace) -> None:
    token = discover_bluecloud_token()
    data = api_request("GET", "/api/user/notes-sync", token)
    if args.json:
        print(json.dumps(data, ensure_ascii=False, indent=2))
        return
    notes = data.get("notes", [])
    print(f"Account: {data.get('username')} ({data.get('cloudUserId')}) | Notes: {len(notes)} | rev={data.get('revision')}")
    for n in notes:
        atts = len(n.get("attachments") or [])
        print(f"- [{n.get('id')}] {n.get('title')!r} (updated={n.get('updatedAt')}, attachments={atts})")


def cmd_notes_push(args: argparse.Namespace) -> None:
    token = discover_bluecloud_token()
    now_iso = time_now_iso()
    atts = [upload_attachment(token, p, args.storage) for p in (args.attach or [])]
    body = args.body or ""
    if args.body_file:
        body = Path(args.body_file).read_text(encoding="utf-8")
    note = {
        "id": args.id or str(uuid.uuid4()),
        "title": args.title,
        "body": body,
        "imagePaths": [],
        "attachments": atts,
        "createdAt": now_iso,
        "updatedAt": now_iso,
        "lastModifiedByDevice": socket.gethostname(),
        "lastModifiedByPlatform": current_platform(),
    }
    resp = api_request(
        "POST",
        "/api/user/notes-sync",
        token,
        payload={
            "notes": [note],
            "deletedIds": [],
            "deviceId": socket.gethostname(),
            "platform": current_platform(),
        },
    )
    print(json.dumps({"ok": True, "revision": resp.get("revision"), "noteId": note["id"], "attachments": len(atts)}, ensure_ascii=False))


def time_now_iso() -> str:
    from datetime import datetime, timezone
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def cmd_handoff_send(args: argparse.Namespace) -> None:
    token = discover_bluecloud_token()
    instructions = args.instructions or ""
    if args.instructions_file:
        instructions = Path(args.instructions_file).read_text(encoding="utf-8")
    attachments = [upload_attachment(token, p, args.storage) for p in (args.attach or [])]
    payload = {
        "title": args.title,
        "instructions": instructions,
        "project": args.project,
        "sourceDevice": socket.gethostname(),
        "sourcePlatform": current_platform(),
        "targetPlatform": args.to,
        "attachments": attachments,
    }
    if args.note_id:
        payload["noteId"] = args.note_id
    resp = api_request("POST", "/api/for-ai/handoffs", token, payload=payload)
    handoff = resp["handoff"]
    mailbox_out = notify_agent_mailbox(handoff) if args.notify_mailbox else None
    print(json.dumps({"ok": True, "handoff": handoff, "mailbox": mailbox_out}, ensure_ascii=False, indent=2))


def cmd_handoff_list(args: argparse.Namespace) -> None:
    token = discover_bluecloud_token()
    params = {}
    if args.target:
        params["target"] = args.target
    if args.status:
        params["status"] = args.status
    if args.project:
        params["project"] = args.project
    qs = f"?{urllib.parse.urlencode(params)}" if params else ""
    data = api_request("GET", f"/api/for-ai/handoffs{qs}", token)
    if args.json:
        print(json.dumps(data, ensure_ascii=False, indent=2))
        return
    items = data.get("handoffs", [])
    print(f"Handoffs ({len(items)}):")
    for h in items:
        atts = len(h.get("attachments") or [])
        print(
            f"- [{h.get('id')}] {h.get('title')!r} "
            f"({h.get('sourcePlatform') or '?'} -> {h.get('targetPlatform')}, "
            f"status={h.get('status')}, attachments={atts})"
        )


def cmd_handoff_pull(args: argparse.Namespace) -> None:
    token = discover_bluecloud_token()
    data = api_request("GET", "/api/for-ai/handoffs", token)
    match = next((h for h in data.get("handoffs", []) if h.get("id") == args.handoff_id), None)
    if not match:
        raise RuntimeError(f"Handoff ID를 찾지 못했습니다: {args.handoff_id}")
    out_dir = Path(args.out).expanduser().resolve() / match["id"]
    downloaded = []
    for att in match.get("attachments", []):
        p = download_attachment(token, att, out_dir)
        downloaded.append(str(p))
    print(json.dumps({"ok": True, "handoff": match, "downloadedFiles": downloaded}, ensure_ascii=False, indent=2))


def cmd_handoff_complete(args: argparse.Namespace) -> None:
    token = discover_bluecloud_token()
    payload: Dict[str, Any] = {"status": args.status}
    if args.summary is not None:
        payload["resultSummary"] = args.summary
    resp = api_request("PATCH", f"/api/for-ai/handoffs/{args.handoff_id}", token, payload=payload)
    print(json.dumps(resp, ensure_ascii=False, indent=2))


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="FOR AI Cross-Device Notes & 5 GiB Handoff CLI")
    sub = p.add_subparsers(dest="group", required=True)

    notes_p = sub.add_parser("notes", help="Manage synced FOR AI notes")
    notes_sub = notes_p.add_subparsers(dest="cmd", required=True)

    nl = notes_sub.add_parser("list", help="List cloud synced notes")
    nl.add_argument("--json", action="store_true")
    nl.set_defaults(func=cmd_notes_list)

    np = notes_sub.add_parser("push", help="Push/merge a note with optional <=5 GiB attachments")
    np.add_argument("--id", help="Existing note ID to update")
    np.add_argument("--title", required=True)
    np.add_argument("--body", default="")
    np.add_argument("--body-file")
    np.add_argument("--attach", action="append", help="Path to file (up to 5 GiB); repeatable")
    np.add_argument("--storage", choices=["auto", "gdrive", "bluecloud_blob"], default="auto")
    np.set_defaults(func=cmd_notes_push)

    hof_p = sub.add_parser("handoff", help="Cross-device AI agent handoffs (up to 5 GiB files)")
    hof_sub = hof_p.add_subparsers(dest="cmd", required=True)

    hs = hof_sub.add_parser("send", help="Create and send a handoff task + optional attachments")
    hs.add_argument("--to", default="any", choices=["mac", "windows", "any"])
    hs.add_argument("--project", default="general")
    hs.add_argument("--title", required=True)
    hs.add_argument("--instructions", default="")
    hs.add_argument("--instructions-file")
    hs.add_argument("--note-id")
    hs.add_argument("--attach", action="append", help="Path to file (up to 5 GiB); repeatable")
    hs.add_argument("--storage", choices=["auto", "gdrive", "bluecloud_blob"], default="auto")
    hs.add_argument("--notify-mailbox", action="store_true", help="Also ping Agent Mailbox")
    hs.set_defaults(func=cmd_handoff_send)

    hl = hof_sub.add_parser("list", help="List handoffs")
    hl.add_argument("--target", choices=["mac", "windows", "any"])
    hl.add_argument("--status", choices=["pending", "in_progress", "completed", "cancelled", "failed"])
    hl.add_argument("--project")
    hl.add_argument("--json", action="store_true")
    hl.set_defaults(func=cmd_handoff_list)

    hp = hof_sub.add_parser("pull", help="Download a handoff's attachments and print details")
    hp.add_argument("handoff_id")
    hp.add_argument("--out", default=str(Path.home() / "Downloads/For_AI_Handoffs"))
    hp.set_defaults(func=cmd_handoff_pull)

    hc = hof_sub.add_parser("complete", help="Update a handoff status")
    hc.add_argument("handoff_id")
    hc.add_argument("--status", default="completed", choices=["pending", "in_progress", "completed", "cancelled", "failed"])
    hc.add_argument("--summary")
    hc.set_defaults(func=cmd_handoff_complete)

    return p


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    try:
        args.func(args)
        return 0
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
