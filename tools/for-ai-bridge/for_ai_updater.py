#!/usr/bin/env python3
"""Safe self-updater and auto-update scheduler for FOR AI & FOR AI MCP.

Supports checking GitHub/git remote for updates, fast-forward applying updates,
re-syncing CLI shims/skills, optionally rebuilding the Rust core library, and
installing/removing a periodic background auto-update schedule (macOS LaunchAgent
or Linux user crontab).
"""

from __future__ import annotations

import argparse
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional

DEFAULT_REMOTE_URL = "https://github.com/delight0517-art/for-ai.git"
DEFAULT_BRANCH = "main"
LAUNCHAGENT_LABEL = "com.forai.autoupdate"
CRON_MARKER = "# for-ai-autoupdate"
MAX_LOG_LINES = 200


def for_ai_home() -> Path:
    override = (os.environ.get("FOR_AI_HOME") or "").strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / ".for-ai"


def default_repo_dir() -> Path:
    override = (os.environ.get("FOR_AI_REPO_DIR") or "").strip()
    if override:
        return Path(override).expanduser()
    installed = for_ai_home() / "repo"
    if (installed / ".git").exists():
        return installed
    local_checkout = Path(__file__).resolve().parent.parent.parent
    if (local_checkout / ".git").exists():
        return local_checkout
    return installed


def update_state_path() -> Path:
    override = (os.environ.get("FOR_AI_UPDATE_STATE_FILE") or "").strip()
    if override:
        return Path(override).expanduser()
    return for_ai_home() / "update-state.json"


def update_log_path() -> Path:
    return for_ai_home() / "logs" / "update.log"


def launchagent_plist_path() -> Path:
    return Path.home() / "Library" / "LaunchAgents" / f"{LAUNCHAGENT_LABEL}.plist"


def _utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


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


def _append_log(line: str) -> None:
    log_file = update_log_path()
    log_file.parent.mkdir(parents=True, exist_ok=True)
    entry = f"[{_utc_now_iso()}] {line}\n"
    existing: List[str] = []
    if log_file.exists():
        try:
            existing = log_file.read_text(encoding="utf-8", errors="replace").splitlines(keepends=True)
        except OSError:
            existing = []
    combined = (existing + [entry])[-MAX_LOG_LINES:]
    log_file.write_text("".join(combined), encoding="utf-8")


def _run_git(repo_dir: Path, args: List[str], timeout: float = 25.0) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(repo_dir), *args],
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def read_local_version(repo_dir: Path) -> str:
    version_file = repo_dir / "VERSION"
    if version_file.exists():
        text = version_file.read_text(encoding="utf-8", errors="replace").strip()
        if text:
            return text.splitlines()[0].strip()
    pubspec = repo_dir / "pubspec.yaml"
    if pubspec.exists():
        for raw in pubspec.read_text(encoding="utf-8", errors="replace").splitlines():
            if raw.startswith("version:"):
                return raw.split(":", 1)[1].strip()
    return "0.0.0"


def read_remote_version(repo_dir: Path, ref: str) -> Optional[str]:
    proc = _run_git(repo_dir, ["show", f"{ref}:VERSION"])
    if proc.returncode == 0 and proc.stdout.strip():
        return proc.stdout.strip().splitlines()[0].strip()
    proc = _run_git(repo_dir, ["show", f"{ref}:pubspec.yaml"])
    if proc.returncode == 0:
        for raw in proc.stdout.splitlines():
            if raw.startswith("version:"):
                return raw.split(":", 1)[1].strip()
    return None


def read_update_state() -> Dict[str, Any]:
    path = update_state_path()
    if not path.exists():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def write_update_state(patch: Dict[str, Any]) -> Dict[str, Any]:
    state = read_update_state()
    state.update(patch)
    _atomic_write_json(update_state_path(), state)
    return state


def is_auto_update_enabled() -> bool:
    if sys.platform == "darwin":
        return launchagent_plist_path().exists()
    if shutil.which("crontab"):
        proc = subprocess.run(["crontab", "-l"], capture_output=True, text=True)
        return proc.returncode == 0 and CRON_MARKER in proc.stdout
    return False


def read_cached_update_status(max_age_seconds: int = 21600) -> Optional[Dict[str, Any]]:
    state = read_update_state()
    if not state:
        return None
    checked_epoch = float(state.get("lastCheckedEpoch") or 0)
    stale = (time.time() - checked_epoch) > max_age_seconds if checked_epoch else True
    return {
        "localVersion": state.get("localVersion"),
        "remoteVersion": state.get("remoteVersion"),
        "localSha": state.get("localSha"),
        "remoteSha": state.get("remoteSha"),
        "updateAvailable": bool(state.get("updateAvailable")),
        "commitsBehind": int(state.get("commitsBehind") or 0),
        "lastCheckedAt": state.get("lastCheckedAt"),
        "lastUpdatedAt": state.get("lastUpdatedAt"),
        "autoUpdateEnabled": is_auto_update_enabled(),
        "stale": stale,
    }


def _resolve_remote_branch(repo_dir: Path, remote: str, branch: str) -> str:
    if branch:
        return branch
    head_ref = _run_git(repo_dir, ["symbolic-ref", "--short", f"refs/remotes/{remote}/HEAD"])
    if head_ref.returncode == 0 and head_ref.stdout.strip():
        full = head_ref.stdout.strip()
        if full.startswith(f"{remote}/"):
            return full.split("/", 1)[1]
    cur = _run_git(repo_dir, ["rev-parse", "--abbrev-ref", "HEAD"])
    if cur.returncode == 0 and cur.stdout.strip() and cur.stdout.strip() != "HEAD":
        return cur.stdout.strip()
    return DEFAULT_BRANCH


def check_for_updates(
    repo_dir: Optional[Path] = None,
    *,
    remote: str = "origin",
    branch: str = "",
    fetch: bool = True,
) -> Dict[str, Any]:
    repo = (repo_dir or default_repo_dir()).expanduser().resolve()
    if not (repo / ".git").exists():
        return {
            "ok": False,
            "error": f"Git repository not found at {repo}",
            "repoDir": str(repo),
            "updateAvailable": False,
        }

    target_branch = _resolve_remote_branch(repo, remote, branch)
    remote_check = _run_git(repo, ["remote", "get-url", remote])
    if remote_check.returncode != 0:
        return {
            "ok": False,
            "error": f"Git remote '{remote}' is not configured in {repo}",
            "repoDir": str(repo),
            "updateAvailable": False,
        }

    if fetch:
        fetch_proc = _run_git(repo, ["fetch", "--quiet", remote, target_branch], timeout=30.0)
        if fetch_proc.returncode != 0:
            err = (fetch_proc.stderr or fetch_proc.stdout or "git fetch failed").strip()
            write_update_state({
                "lastCheckedAt": _utc_now_iso(),
                "lastCheckedEpoch": time.time(),
                "lastCheckError": err,
                "repoDir": str(repo),
            })
            return {
                "ok": False,
                "error": err,
                "repoDir": str(repo),
                "updateAvailable": False,
            }

    local_sha = _run_git(repo, ["rev-parse", "HEAD"]).stdout.strip()
    remote_ref = f"{remote}/{target_branch}"
    remote_sha_proc = _run_git(repo, ["rev-parse", remote_ref])
    if remote_sha_proc.returncode != 0:
        return {
            "ok": False,
            "error": f"Remote ref '{remote_ref}' not found",
            "repoDir": str(repo),
            "updateAvailable": False,
        }
    remote_sha = remote_sha_proc.stdout.strip()
    behind_proc = _run_git(repo, ["rev-list", "--count", f"HEAD..{remote_ref}"])
    ahead_proc = _run_git(repo, ["rev-list", "--count", f"{remote_ref}..HEAD"])
    commits_behind = int((behind_proc.stdout or "0").strip() or 0)
    commits_ahead = int((ahead_proc.stdout or "0").strip() or 0)
    dirty = bool(_run_git(repo, ["status", "--porcelain"]).stdout.strip())
    local_version = read_local_version(repo)
    remote_version = read_remote_version(repo, remote_ref) or local_version
    update_available = commits_behind > 0

    payload = {
        "ok": True,
        "repoDir": str(repo),
        "remote": remote,
        "remoteUrl": remote_check.stdout.strip(),
        "branch": target_branch,
        "localVersion": local_version,
        "remoteVersion": remote_version,
        "localSha": local_sha[:12],
        "remoteSha": remote_sha[:12],
        "commitsBehind": commits_behind,
        "commitsAhead": commits_ahead,
        "dirty": dirty,
        "updateAvailable": update_available,
        "autoUpdateEnabled": is_auto_update_enabled(),
        "lastCheckedAt": _utc_now_iso(),
        "lastCheckedEpoch": time.time(),
        "lastCheckError": None,
    }
    write_update_state(payload)
    return payload


def apply_update(
    repo_dir: Optional[Path] = None,
    *,
    remote: str = "origin",
    branch: str = "",
    force: bool = False,
    rebuild_rust: bool = True,
    resync_install: bool = True,
) -> Dict[str, Any]:
    repo = (repo_dir or default_repo_dir()).expanduser().resolve()
    check = check_for_updates(repo, remote=remote, branch=branch, fetch=True)
    if not check.get("ok"):
        _append_log(f"check failed: {check.get('error')}")
        return check

    if not check["updateAvailable"]:
        write_update_state({"lastUpdateResult": "up_to_date"})
        return {
            **check,
            "updated": False,
            "status": "up_to_date",
            "message": f"FOR AI is already up to date ({check['localVersion']} @ {check['localSha']}).",
        }

    if check["dirty"] and not force:
        msg = "Repository has local modifications; skipping update to preserve local changes."
        _append_log(f"skipped (dirty): {repo}")
        write_update_state({"lastUpdateResult": "skipped_dirty"})
        return {
            **check,
            "ok": False,
            "updated": False,
            "status": "skipped_dirty",
            "error": msg,
        }

    target_branch = check["branch"]
    remote_ref = f"{remote}/{target_branch}"
    prev_sha = check["localSha"]
    prev_version = check["localVersion"]

    changed_files_proc = _run_git(repo, ["diff", "--name-only", f"HEAD..{remote_ref}"])
    changed_files = [line.strip() for line in changed_files_proc.stdout.splitlines() if line.strip()]

    if force and check["dirty"]:
        _run_git(repo, ["reset", "--hard", remote_ref], timeout=30.0)
        merge_ok = True
        merge_err = ""
    else:
        merge_proc = _run_git(repo, ["merge", "--ff-only", remote_ref], timeout=30.0)
        merge_ok = merge_proc.returncode == 0
        merge_err = (merge_proc.stderr or merge_proc.stdout or "").strip()

    if not merge_ok:
        _append_log(f"fast-forward failed: {merge_err}")
        write_update_state({"lastUpdateResult": "merge_failed", "lastUpdateError": merge_err})
        return {
            **check,
            "ok": False,
            "updated": False,
            "status": "merge_failed",
            "error": merge_err or "Fast-forward merge failed (branch diverged).",
        }

    rust_rebuilt = False
    if (
        rebuild_rust
        and sys.platform == "darwin"
        and shutil.which("cargo")
        and (any(f.startswith("crates/") for f in changed_files) or not (repo / "tools/for-ai-bridge/bin/libfor_ai_core.dylib").exists())
    ):
        build_script = repo / "tools/for-ai-bridge/build_rust_core.sh"
        if build_script.exists():
            res = subprocess.run(["bash", str(build_script)], cwd=str(repo), capture_output=True, text=True, timeout=180)
            rust_rebuilt = res.returncode == 0

    resynced = False
    if resync_install and (repo / "install.sh").exists():
        res = subprocess.run(
            ["bash", str(repo / "install.sh"), "--sync-only"],
            cwd=str(repo),
            capture_output=True,
            text=True,
            timeout=60,
        )
        resynced = res.returncode == 0

    new_sha = _run_git(repo, ["rev-parse", "HEAD"]).stdout.strip()[:12]
    new_version = read_local_version(repo)
    now_iso = _utc_now_iso()
    _append_log(f"updated {prev_version} ({prev_sha}) -> {new_version} ({new_sha})")

    result = {
        "ok": True,
        "updated": True,
        "status": "updated",
        "repoDir": str(repo),
        "previousVersion": prev_version,
        "currentVersion": new_version,
        "localVersion": new_version,
        "remoteVersion": new_version,
        "previousSha": prev_sha,
        "currentSha": new_sha,
        "localSha": new_sha,
        "remoteSha": new_sha,
        "updateAvailable": False,
        "commitsBehind": 0,
        "changedFilesCount": len(changed_files),
        "rustRebuilt": rust_rebuilt,
        "resyncedInstall": resynced,
        "lastUpdatedAt": now_iso,
        "lastUpdateResult": "updated",
        "lastUpdateError": None,
        "message": f"Updated FOR AI from {prev_version} ({prev_sha}) to {new_version} ({new_sha}).",
    }
    write_update_state(result)
    return result


def enable_auto_update(
    *,
    repo_dir: Optional[Path] = None,
    interval_hours: int = 6,
) -> Dict[str, Any]:
    interval_hours = max(1, min(int(interval_hours), 168))
    repo = (repo_dir or default_repo_dir()).expanduser().resolve()
    updater_script = repo / "tools/for-ai-bridge/for_ai_updater.py"
    if not updater_script.exists():
        updater_script = Path(__file__).resolve()
    python_bin = sys.executable or shutil.which("python3") or "/usr/bin/python3"

    if sys.platform == "darwin":
        plist_path = launchagent_plist_path()
        plist_path.parent.mkdir(parents=True, exist_ok=True)
        logs_dir = for_ai_home() / "logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        plist_data = {
            "Label": LAUNCHAGENT_LABEL,
            "ProgramArguments": [
                python_bin,
                str(updater_script),
                "--auto",
                "--interval",
                str(interval_hours),
            ],
            "RunAtLoad": True,
            "StartInterval": interval_hours * 3600,
            "StandardOutPath": str(logs_dir / "autoupdate.out.log"),
            "StandardErrorPath": str(logs_dir / "autoupdate.err.log"),
            "EnvironmentVariables": {
                "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                "FOR_AI_HOME": str(for_ai_home()),
                "FOR_AI_REPO_DIR": str(repo),
            },
        }
        with plist_path.open("wb") as fh:
            plistlib.dump(plist_data, fh)
        os.chmod(plist_path, 0o600)
        uid = os.getuid()
        subprocess.run(["launchctl", "bootout", f"gui/{uid}/{LAUNCHAGENT_LABEL}"], capture_output=True)
        boot = subprocess.run(["launchctl", "bootstrap", f"gui/{uid}", str(plist_path)], capture_output=True, text=True)
        write_update_state({"autoUpdateEnabled": True, "autoUpdateIntervalHours": interval_hours})
        return {
            "ok": True,
            "enabled": True,
            "scheduler": "launchd",
            "plistPath": str(plist_path),
            "intervalHours": interval_hours,
            "launchctlLoaded": boot.returncode == 0,
        }

    if shutil.which("crontab"):
        current = subprocess.run(["crontab", "-l"], capture_output=True, text=True)
        lines = [ln for ln in (current.stdout or "").splitlines() if CRON_MARKER not in ln]
        cron_cmd = f"0 */{min(interval_hours, 23)} * * * FOR_AI_HOME={for_ai_home()} FOR_AI_REPO_DIR={repo} {python_bin} {updater_script} --auto --interval {interval_hours} {CRON_MARKER}"
        lines.append(cron_cmd)
        proc = subprocess.run(["crontab", "-"], input="\n".join(lines) + "\n", text=True, capture_output=True)
        if proc.returncode != 0:
            return {"ok": False, "error": proc.stderr.strip() or "Failed to install crontab"}
        write_update_state({"autoUpdateEnabled": True, "autoUpdateIntervalHours": interval_hours})
        return {"ok": True, "enabled": True, "scheduler": "cron", "intervalHours": interval_hours}

    return {"ok": False, "error": "No supported scheduler (launchd/crontab) found"}


def disable_auto_update() -> Dict[str, Any]:
    removed = False
    if sys.platform == "darwin":
        plist_path = launchagent_plist_path()
        uid = os.getuid()
        subprocess.run(["launchctl", "bootout", f"gui/{uid}/{LAUNCHAGENT_LABEL}"], capture_output=True)
        if plist_path.exists():
            plist_path.unlink()
            removed = True
    elif shutil.which("crontab"):
        current = subprocess.run(["crontab", "-l"], capture_output=True, text=True)
        if current.returncode == 0 and CRON_MARKER in current.stdout:
            lines = [ln for ln in current.stdout.splitlines() if CRON_MARKER not in ln]
            subprocess.run(["crontab", "-"], input=("\n".join(lines) + "\n") if lines else "", text=True, capture_output=True)
            removed = True
    write_update_state({"autoUpdateEnabled": False})
    return {"ok": True, "enabled": False, "removed": removed}


def run_auto_tick(
    *,
    repo_dir: Optional[Path] = None,
    remote: str = "origin",
    branch: str = "",
    interval_hours: int = 6,
    force: bool = False,
) -> Dict[str, Any]:
    if os.environ.get("FOR_AI_NO_AUTO_UPDATE") == "1":
        return {"ok": True, "skipped": True, "reason": "FOR_AI_NO_AUTO_UPDATE=1"}
    state = read_update_state()
    last_epoch = float(state.get("lastCheckedEpoch") or 0)
    min_age = max(60, int(interval_hours) * 3600 - 60)
    if not force and last_epoch and (time.time() - last_epoch) < min_age:
        return {
            "ok": True,
            "skipped": True,
            "reason": "checked_recently",
            "lastCheckedAt": state.get("lastCheckedAt"),
            "updateAvailable": bool(state.get("updateAvailable")),
        }
    return apply_update(repo_dir=repo_dir, remote=remote, branch=branch, force=False)


def status_summary(repo_dir: Optional[Path] = None) -> Dict[str, Any]:
    repo = (repo_dir or default_repo_dir()).expanduser().resolve()
    state = read_update_state()
    local_sha = ""
    if (repo / ".git").exists():
        local_sha = _run_git(repo, ["rev-parse", "HEAD"]).stdout.strip()[:12]
    return {
        "ok": True,
        "forAiHome": str(for_ai_home()),
        "repoDir": str(repo),
        "repoExists": (repo / ".git").exists(),
        "localVersion": read_local_version(repo) if repo.exists() else None,
        "localSha": local_sha or state.get("localSha"),
        "remoteVersion": state.get("remoteVersion"),
        "remoteSha": state.get("remoteSha"),
        "updateAvailable": bool(state.get("updateAvailable")),
        "autoUpdateEnabled": is_auto_update_enabled(),
        "lastCheckedAt": state.get("lastCheckedAt"),
        "lastUpdatedAt": state.get("lastUpdatedAt"),
        "lastUpdateResult": state.get("lastUpdateResult"),
    }


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="FOR AI & FOR AI MCP self-updater")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--check", action="store_true", help="Check remote for updates")
    group.add_argument("--apply", action="store_true", help="Fetch and apply updates")
    group.add_argument("--auto", action="store_true", help="Run scheduled auto-update tick")
    group.add_argument("--status", action="store_true", help="Show local update status")
    group.add_argument("--enable-auto", action="store_true", help="Enable periodic background auto-updates")
    group.add_argument("--disable-auto", action="store_true", help="Disable periodic background auto-updates")
    parser.add_argument("--repo", help="Override FOR AI repository directory")
    parser.add_argument("--remote", default="origin", help="Git remote name (default: origin)")
    parser.add_argument("--branch", default="", help="Git branch name (default: tracked branch / main)")
    parser.add_argument("--interval", type=int, default=6, help="Auto-update interval in hours (default: 6)")
    parser.add_argument("--force", action="store_true", help="Force update even if working tree has local changes")
    parser.add_argument("--no-resync", action="store_true", help="Skip install.sh --sync-only after updating")
    parser.add_argument("--no-rust", action="store_true", help="Skip rebuilding Rust core dylib")
    parser.add_argument("--json", action="store_true", help="Output JSON (always JSON)")
    args = parser.parse_args(argv)

    repo = Path(args.repo).expanduser() if args.repo else None

    if args.status:
        res = status_summary(repo)
    elif args.check:
        res = check_for_updates(repo, remote=args.remote, branch=args.branch, fetch=True)
    elif args.enable_auto:
        res = enable_auto_update(repo_dir=repo, interval_hours=args.interval)
    elif args.disable_auto:
        res = disable_auto_update()
    elif args.auto:
        res = run_auto_tick(
            repo_dir=repo,
            remote=args.remote,
            branch=args.branch,
            interval_hours=args.interval,
            force=args.force,
        )
    else:
        res = apply_update(
            repo_dir=repo,
            remote=args.remote,
            branch=args.branch,
            force=args.force,
            rebuild_rust=not args.no_rust,
            resync_install=not args.no_resync,
        )

    print(json.dumps(res, ensure_ascii=False, indent=2))
    return 0 if res.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main())
