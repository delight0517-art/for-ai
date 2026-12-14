#!/usr/bin/env python3
"""
Non-destructive bidirectional Windows <-> Mac For AI synchronization, parity verification,
and safe LaunchAgent handoff watcher.

Subcommands:
  status [--json]
  sync --to mac|windows [--dry-run] [--verify]
  watch-handoffs --once [--out <dir>] [--onlychat-url <url>] [--min-chars <n>]

Never prints tokens/secrets and never touches platform-specific folders (`macos/`, `ios/`,
`android/`, `windows/`, `lib/services/for_ai_mac_connection.dart`, `tools/for-ai-connector/`).
"""

import argparse
import datetime
import hashlib
import json
import os
import shlex
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path
from typing import Any, Dict, List, Optional

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
MANIFEST_PATH = SCRIPT_DIR / "cross_os_parity_manifest.json"

if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from for_ai_handoff import (
    api_request,
    current_platform,
    discover_bluecloud_token,
)
from for_ai_onlychat_sync import (
    collect_candidates,
    default_state_file,
    discover_onlychat_endpoint,
    discover_onlychat_token,
    load_state,
    post_to_onlychat,
    save_state,
)

SHARED_SYNC_FILES: List[str] = [
    "lib/data/for_ai_note_store.dart",
    "lib/services/blue_cloud_sync_service.dart",
    "lib/services/for_ai_chunk_diff_service.dart",
    "lib/services/for_ai_desktop_drive_service.dart",
    "lib/services/for_ai_local_diagnostics_api.dart",
    "lib/services/for_ai_note_history_service.dart",
    "lib/services/for_ai_onlychat_bridge.dart",
    "lib/services/for_ai_os_parity_service.dart",
    "lib/ui/for_ai_chart_card.dart",
    "lib/ui/for_ai_connector_screen.dart",
    "lib/ui/for_ai_mac_notes_screen.dart",
    "lib/ui/for_ai_request_screen.dart",
    "test/for_ai_ver6_upgrade_test.dart",
    "test/for_ai_outbox_retry_test.dart",
    "test/for_ai_request_screen_test.dart",
    "test/blue_cloud_cross_device_sync_test.dart",
    "tools/for-ai-bridge/for_ai_handoff.py",
    "tools/for-ai-bridge/for_ai_onlychat_sync.py",
    "tools/for-ai-bridge/for_ai_cross_os_sync.py",
    "tools/for-ai-bridge/plover_steno_sync.py",
    "tools/for-ai-bridge/test_plover_steno_sync.py",
    "tools/for-ai-bridge/cross_os_parity_manifest.json",
]

PRESERVED_PREFIXES = (
    "lib/main.dart",
    "macos/",
    "ios/",
    "android/",
    "windows/",
    "lib/services/for_ai_mac_connection.dart",
    "tools/for-ai-connector/",
    "test/for_ai_mac_notes_screen_test.dart",
)

DEFAULT_MAC_REPO = os.environ.get("FOR_AI_MAC_REPO") or str(REPO_ROOT)
DEFAULT_SSH_HOST = os.environ.get("FOR_AI_MAC_SSH_HOST", "macdev")


def _load_manifest() -> Dict[str, Any]:
    if MANIFEST_PATH.exists():
        try:
            data = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
        except Exception:
            pass
    return {"schemaVersion": 1, "version": "1.2.0+141", "sharedSyncFiles": SHARED_SYNC_FILES, "features": []}


def _shared_files_list(manifest: Dict[str, Any]) -> List[str]:
    raw = manifest.get("sharedSyncFiles") or SHARED_SYNC_FILES
    out: List[str] = []
    for p in raw:
        norm = str(p).replace("\\", "/").lstrip("/")
        if any(norm == pref or norm.startswith(pref) for pref in PRESERVED_PREFIXES):
            continue
        if norm not in out:
            out.append(norm)
    return out


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _local_hashes(repo: Path, rel_paths: List[str]) -> Dict[str, Optional[str]]:
    result: Dict[str, Optional[str]] = {}
    for rel in rel_paths:
        p = repo / rel
        if p.exists() and p.is_file():
            result[rel] = _sha256_bytes(p.read_bytes())
        else:
            result[rel] = None
    return result


def _ssh_python(ssh_host: str, py_code: str, stdin_bytes: Optional[bytes] = None) -> bytes:
    if stdin_bytes is not None:
        # Quote py_code for remote login shell (zsh/bash) so stdin carries raw file bytes cleanly.
        remote_cmd = f"python3 -c {shlex.quote(py_code)}"
        cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", ssh_host, remote_cmd]
        proc = subprocess.run(cmd, input=stdin_bytes, capture_output=True)
    else:
        cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", ssh_host, "python3", "-"]
        proc = subprocess.run(cmd, input=py_code.encode("utf-8"), capture_output=True)
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", "replace").strip()
        raise RuntimeError(f"SSH command failed on {ssh_host} (rc={proc.returncode}): {err}")
    return proc.stdout


def _fetch_remote_hashes(ssh_host: str, mac_repo: str, rel_paths: List[str]) -> Dict[str, Optional[str]]:
    payload = json.dumps({"repo": mac_repo, "paths": rel_paths})
    script = f"""
import hashlib, json, pathlib
cfg = json.loads({payload!r})
repo = pathlib.Path(cfg["repo"])
out = {{}}
for rel in cfg["paths"]:
    p = repo / rel
    out[rel] = hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else None
pub = repo / "pubspec.yaml"
ver = None
if pub.is_file():
    for line in pub.read_text(encoding="utf-8", errors="replace").splitlines():
        if line.startswith("version:"):
            ver = line.split(":", 1)[1].strip()
            break
print(json.dumps({{"hashes": out, "pubspecVersion": ver}}))
"""
    raw = _ssh_python(ssh_host, script).decode("utf-8")
    return json.loads(raw)


def _read_local_pubspec_version(repo: Path) -> Optional[str]:
    pub = repo / "pubspec.yaml"
    if not pub.is_file():
        return None
    for line in pub.read_text(encoding="utf-8", errors="replace").splitlines():
        if line.startswith("version:"):
            return line.split(":", 1)[1].strip()
    return None


def cmd_status(args: argparse.Namespace) -> int:
    manifest = _load_manifest()
    files = _shared_files_list(manifest)
    local_repo = Path(args.repo).resolve()
    local_hashes = _local_hashes(local_repo, files)
    local_ver = _read_local_pubspec_version(local_repo)

    remote_info: Dict[str, Any] = {}
    remote_error: Optional[str] = None
    if current_platform() == "windows" and not args.local_only:
        try:
            remote_info = _fetch_remote_hashes(args.ssh_host, args.mac_repo, files)
        except Exception as exc:
            remote_error = str(exc)

    remote_hashes = remote_info.get("hashes") or {}
    drifted: List[Dict[str, Any]] = []
    if remote_hashes:
        for rel in files:
            l_sha = local_hashes.get(rel)
            r_sha = remote_hashes.get(rel)
            if l_sha != r_sha:
                drifted.append({"path": rel, "localSha256": l_sha, "remoteSha256": r_sha})

    features = manifest.get("features") or []
    summary = {
        "ok": True,
        "platform": current_platform(),
        "manifestVersion": manifest.get("version"),
        "localRepo": str(local_repo),
        "localVersion": local_ver,
        "macRepo": args.mac_repo,
        "remoteVersion": remote_info.get("pubspecVersion"),
        "remoteError": remote_error,
        "sharedFileCount": len(files),
        "driftedCount": len(drifted) if remote_hashes else None,
        "driftedFiles": drifted,
        "paritySummary": {
            "total": len(features),
            "implemented": sum(1 for f in features if f.get("status") == "implemented"),
            "needsAttention": sum(
                1 for f in features if f.get("status") in ("pending", "needs_verification")
            ),
        },
    }
    if args.json:
        print(json.dumps(summary, ensure_ascii=False, indent=2))
    else:
        print(f"For AI Cross-OS Sync Status (manifest={summary['manifestVersion']}, local={local_ver}, remote={summary['remoteVersion']})")
        if remote_error:
            print(f"Remote check skipped/error: {remote_error}")
        elif drifted:
            print(f"Drifted shared files ({len(drifted)}):")
            for d in drifted:
                print(f"  - {d['path']}")
        else:
            print(f"All {len(files)} shared files match byte-for-byte between Windows and Mac.")
    return 0


def _write_remote_file_atomic(
    ssh_host: str,
    mac_repo: str,
    rel_path: str,
    content: bytes,
    backup_root: str,
) -> str:
    py_code = (
        "import hashlib, os, pathlib, shutil, sys;"
        f"repo=pathlib.Path({mac_repo!r}); rel={rel_path!r};"
        f"dest=repo/rel; dest.parent.mkdir(parents=True, exist_ok=True);"
        f"bk=pathlib.Path({backup_root!r})/rel;"
        "bk.parent.mkdir(parents=True, exist_ok=True);"
        "dest.is_file() and shutil.copy2(dest, bk);"
        "data=sys.stdin.buffer.read();"
        "tmp=dest.parent / f'.{dest.name}.tmp.{os.getpid()}';"
        "tmp.write_bytes(data);"
        "os.replace(tmp, dest);"
        "print(hashlib.sha256(dest.read_bytes()).hexdigest())"
    )
    out = _ssh_python(ssh_host, py_code, stdin_bytes=content).decode("utf-8").strip()
    return out


def _read_remote_file_bytes(ssh_host: str, mac_repo: str, rel_path: str) -> bytes:
    py_code = (
        "import pathlib, sys;"
        f"p=pathlib.Path({mac_repo!r})/{rel_path!r};"
        "sys.stdout.buffer.write(p.read_bytes())"
    )
    return _ssh_python(ssh_host, py_code, stdin_bytes=b"")


def cmd_sync(args: argparse.Namespace) -> int:
    manifest = _load_manifest()
    files = _shared_files_list(manifest)
    local_repo = Path(args.repo).resolve()
    local_hashes = _local_hashes(local_repo, files)
    remote_info = _fetch_remote_hashes(args.ssh_host, args.mac_repo, files)
    remote_hashes = remote_info.get("hashes") or {}

    ts = time.strftime("%Y%m%d_%H%M%S")
    results: List[Dict[str, Any]] = []

    if args.to == "mac":
        backup_root = f"/tmp/for_ai_cross_sync_backup_{ts}"
        for rel in files:
            src = local_repo / rel
            if not src.is_file():
                continue
            src_bytes = src.read_bytes()
            src_sha = _sha256_bytes(src_bytes)
            rem_sha = remote_hashes.get(rel)
            if rem_sha == src_sha:
                results.append({"path": rel, "action": "unchanged", "sha256": src_sha})
                continue
            if args.dry_run:
                results.append({"path": rel, "action": "would_update_mac", "fromSha": rem_sha, "toSha": src_sha})
                continue
            written_sha = _write_remote_file_atomic(args.ssh_host, args.mac_repo, rel, src_bytes, backup_root)
            if written_sha != src_sha:
                raise RuntimeError(f"SHA256 verification failed after syncing {rel}: expected {src_sha}, got {written_sha}")
            results.append({"path": rel, "action": "updated_mac", "sha256": written_sha})
    else:
        backup_root_local = REPO_ROOT / ".cross_sync_backups" / ts
        for rel in files:
            rem_sha = remote_hashes.get(rel)
            if not rem_sha:
                continue
            loc_sha = local_hashes.get(rel)
            if loc_sha == rem_sha:
                results.append({"path": rel, "action": "unchanged", "sha256": loc_sha})
                continue
            if args.dry_run:
                results.append({"path": rel, "action": "would_update_windows", "fromSha": loc_sha, "toSha": rem_sha})
                continue
            data = _read_remote_file_bytes(args.ssh_host, args.mac_repo, rel)
            if _sha256_bytes(data) != rem_sha:
                raise RuntimeError(f"Remote read checksum mismatch for {rel}")
            dest = local_repo / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            if dest.is_file():
                bk = backup_root_local / rel
                bk.parent.mkdir(parents=True, exist_ok=True)
                bk.write_bytes(dest.read_bytes())
            tmp = dest.parent / f".{dest.name}.tmp.{os.getpid()}"
            tmp.write_bytes(data)
            os.replace(tmp, dest)
            results.append({"path": rel, "action": "updated_windows", "sha256": _sha256_bytes(dest.read_bytes())})

    if args.verify and not args.dry_run:
        post_local = _local_hashes(local_repo, files)
        post_remote = (_fetch_remote_hashes(args.ssh_host, args.mac_repo, files)).get("hashes") or {}
        mismatches = [r for r in files if post_local.get(r) != post_remote.get(r)]
        if mismatches:
            raise RuntimeError(f"Post-sync verification mismatches: {mismatches}")

    out = {
        "ok": True,
        "direction": f"to_{args.to}",
        "dryRun": bool(args.dry_run),
        "changed": sum(1 for r in results if r["action"] != "unchanged"),
        "unchanged": sum(1 for r in results if r["action"] == "unchanged"),
        "results": results,
    }
    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 0


def _atomic_write_json(target: Path, data: Any) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.parent / f".{target.name}.tmp.{os.getpid()}"
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, target)


def _default_inbox_dir() -> Path:
    if sys.platform.startswith("win"):
        base = Path(os.environ.get("LOCALAPPDATA") or (Path.home() / "AppData/Local"))
        return base / "For_AI" / "handoff-inbox"
    return Path.home() / "Library/Application Support/For_AI/handoff-inbox"


def _connector_connection_candidates() -> List[Path]:
    return [
        Path.home() / "Library/Containers/com.rogan.memosquare/Data/Library/Application Support/com.rogan.memosquare/Connector/connection.json",
        Path.home() / "Library/Application Support/For_AI/connection.json",
        Path.home() / ".my-codex/for-ai-connector.json",
    ]


def _format_kst_iso(ms: float) -> str:
    kst = datetime.timezone(datetime.timedelta(hours=9))
    return datetime.datetime.fromtimestamp(ms / 1000.0, tz=kst).isoformat()


def _active_rate_limit_retry_at_ms(
    state: Optional[Dict[str, Any]] = None,
    connector_paths: Optional[List[Path]] = None,
    now_ms: Optional[float] = None,
) -> Optional[int]:
    now = now_ms if now_ms is not None else time.time() * 1000.0
    candidates: List[float] = []
    if isinstance(state, dict):
        try:
            st_retry = float(state.get("blueCloudBackoffUntilMs") or 0)
            if st_retry > now:
                candidates.append(st_retry)
        except Exception:
            pass
    for conn_file in (connector_paths if connector_paths is not None else _connector_connection_candidates()):
        if not conn_file.exists():
            continue
        try:
            data = json.loads(conn_file.read_text(encoding="utf-8"))
            retry_at = float(data.get("retryAt") or 0)
            if retry_at > now:
                candidates.append(retry_at)
        except Exception:
            continue
    return int(max(candidates)) if candidates else None


def cmd_watch_handoffs(args: argparse.Namespace) -> int:
    plat = current_platform()
    out_dir = Path(args.out).expanduser().resolve() if args.out else _default_inbox_dir()
    status_file = out_dir / "handoff-inbox-status.json"
    pending_dir = out_dir / "pending"
    onlychat_ep = discover_onlychat_endpoint(args.onlychat_url)
    state_file = Path(args.state_file).expanduser().resolve() if args.state_file else default_state_file()
    state = load_state(state_file)

    active_retry_ms = _active_rate_limit_retry_at_ms(state=state)
    if active_retry_ms is not None:
        status_payload = {
            "ok": True,
            "status": "rate_limit_backoff",
            "skippedBlueCloud": True,
            "platform": plat,
            "checkedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "retryAt": active_retry_ms,
            "retryAtKST": _format_kst_iso(active_retry_ms),
            "onlyChatEndpoint": onlychat_ep,
            "pendingCount": 0,
        }
        _atomic_write_json(status_file, status_payload)
        print(json.dumps(status_payload, ensure_ascii=False))
        return 0

    try:
        blue_token = discover_bluecloud_token()
    except Exception as exc:
        status_payload = {
            "ok": True,
            "status": "no_token",
            "platform": plat,
            "checkedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "onlyChatEndpoint": onlychat_ep,
            "pendingCount": 0,
            "message": str(exc),
        }
        _atomic_write_json(status_file, status_payload)
        print(json.dumps(status_payload, ensure_ascii=False, indent=2))
        return 0

    try:
        notes_resp = api_request("GET", "/api/user/notes-sync", blue_token)
        if not (notes_resp.get("notes") or []) and (notes_resp.get("revision") or 0) == 0:
            time.sleep(1.5)
            notes_resp = api_request("GET", "/api/user/notes-sync", blue_token)
        handoffs_resp = api_request("GET", "/api/for-ai/handoffs", blue_token)
    except RuntimeError as exc:
        if "HTTP 429" in str(exc):
            backoff_ms = int(time.time() * 1000) + 15 * 60 * 1000
            state["blueCloudBackoffUntilMs"] = backoff_ms
            save_state(state_file, state)
            status_payload = {
                "ok": True,
                "status": "rate_limit_backoff",
                "skippedBlueCloud": False,
                "platform": plat,
                "checkedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "retryAt": backoff_ms,
                "retryAtKST": _format_kst_iso(backoff_ms),
                "onlyChatEndpoint": onlychat_ep,
                "pendingCount": 0,
                "message": str(exc),
            }
            _atomic_write_json(status_file, status_payload)
            print(json.dumps(status_payload, ensure_ascii=False))
            return 0
        raise

    if "blueCloudBackoffUntilMs" in state:
        state.pop("blueCloudBackoffUntilMs", None)
        save_state(state_file, state)

    remote_peer_handoffs: List[Dict[str, Any]] = []
    items, snapshots = collect_candidates(
        notes_resp,
        handoffs_resp,
        state,
        min_chars=args.min_chars,
        remote_peer_handoffs=remote_peer_handoffs,
    )

    local_handoffs: List[Dict[str, Any]] = []
    for h in handoffs_resp.get("handoffs") or []:
        hid = str(h.get("id") or "").strip()
        st = str(h.get("status") or "pending")
        tgt = (str(h.get("targetPlatform") or plat).strip().lower()) or plat
        if hid and st in ("pending", "in_progress") and tgt in (plat, "any"):
            descriptor = {
                "id": hid,
                "title": h.get("title"),
                "project": h.get("project"),
                "sourcePlatform": h.get("sourcePlatform"),
                "targetPlatform": tgt,
                "status": st,
                "instructions": h.get("instructions"),
                "attachments": h.get("attachments") or [],
                "updatedAt": h.get("updatedAt"),
            }
            local_handoffs.append(descriptor)
            _atomic_write_json(pending_dir / f"{hid}.json", descriptor)

    # Remove stale descriptors that are no longer pending for this platform.
    active_ids = {f"{h['id']}.json" for h in local_handoffs}
    if pending_dir.is_dir():
        for existing in pending_dir.glob("*.json"):
            if existing.name not in active_ids:
                try:
                    existing.unlink()
                except Exception:
                    pass

    forwarded_receipt: Optional[Dict[str, Any]] = None
    oc_token = (os.environ.get("ONLY_CHAT_FORAI_TOKEN") or "").strip() or discover_onlychat_token()
    if onlychat_ep and oc_token and items:
        try:
            forwarded_receipt = post_to_onlychat(onlychat_ep, oc_token, items[:50])
            for n in notes_resp.get("notes") or []:
                nid = str(n.get("id") or "")
                body = str(n.get("body") or "")
                if nid in snapshots:
                    state["notes"][nid] = {
                        "bodyHash": hashlib.sha256(body.encode("utf-8")).hexdigest(),
                        "chunks": snapshots[nid],
                        "syncedAt": int(time.time() * 1000),
                    }
            for it in items:
                if it["id"].startswith("hof-"):
                    state["ackedHandoffs"].append(it["id"][4:])
            state["ackedHandoffs"] = state["ackedHandoffs"][-500:]
            save_state(state_file, state)
        except Exception as exc:
            forwarded_receipt = {"ok": False, "error": str(exc)}

    manifest = _load_manifest()
    status_payload = {
        "ok": True,
        "status": "ok",
        "platform": plat,
        "checkedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "manifestVersion": manifest.get("version"),
        "notesCount": len(notes_resp.get("notes") or []),
        "revision": notes_resp.get("revision"),
        "pendingCount": len(local_handoffs),
        "pendingHandoffs": [
            {"id": h["id"], "title": h["title"], "project": h["project"], "status": h["status"]}
            for h in local_handoffs
        ],
        "remotePeerHandoffCount": len(remote_peer_handoffs),
        "eligibleOnlyChatItems": len(items),
        "onlyChatEndpoint": onlychat_ep,
        "onlyChatForwarded": forwarded_receipt,
    }
    _atomic_write_json(status_file, status_payload)
    print(json.dumps(status_payload, ensure_ascii=False, indent=2))
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="FOR AI Cross-OS Synchronization & Safe Handoff Watcher")
    sub = p.add_subparsers(dest="cmd", required=True)

    sp = sub.add_parser("status", help="Compare Windows/Mac shared files and parity manifest")
    sp.add_argument("--json", action="store_true")
    sp.add_argument("--local-only", action="store_true")
    sp.add_argument("--repo", default=str(REPO_ROOT))
    sp.add_argument("--ssh-host", default=DEFAULT_SSH_HOST)
    sp.add_argument("--mac-repo", default=DEFAULT_MAC_REPO)
    sp.set_defaults(func=cmd_status)

    syp = sub.add_parser("sync", help="Safely synchronize allowlisted shared files between Windows and Mac")
    syp.add_argument("--to", required=True, choices=["mac", "windows"])
    syp.add_argument("--dry-run", action="store_true")
    syp.add_argument("--verify", action="store_true")
    syp.add_argument("--repo", default=str(REPO_ROOT))
    syp.add_argument("--ssh-host", default=DEFAULT_SSH_HOST)
    syp.add_argument("--mac-repo", default=DEFAULT_MAC_REPO)
    syp.set_defaults(func=cmd_sync)

    wp = sub.add_parser("watch-handoffs", help="Poll Blue Cloud handoffs non-destructively into local inbox")
    wp.add_argument("--once", action="store_true")
    wp.add_argument("--out", help="Output inbox directory")
    wp.add_argument("--onlychat-url", help="Override loopback OnlyChat URL")
    wp.add_argument("--state-file", help="Override sync state JSON path")
    wp.add_argument("--min-chars", type=int, default=20)
    wp.set_defaults(func=cmd_watch_handoffs)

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
