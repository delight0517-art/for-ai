#!/usr/bin/env python3
"""Safely update a TODO in For AI's Mac-local SharedPreferences plist."""
from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import plistlib
import re
import stat
import subprocess
import tempfile
from datetime import datetime, timezone
from pathlib import Path

PREFS = Path.home() / "Library/Containers/com.rogan.memosquare/Data/Library/Preferences/com.rogan.memosquare.plist"
NOTES_KEY = "flutter.for_ai_multi_notes_v1"
RUNTIME = Path.home() / "Library/Application Support/For_AI/runtime"
CHECKLIST = re.compile(r"^(\s*[-*]\s*)\[([ xX])\](\s*)(.*)$")


def for_ai_pids() -> list[int]:
    result = subprocess.run(
        ["/bin/ps", "-axo", "pid=,comm="],
        check=True,
        capture_output=True,
        text=True,
    )
    pids = []
    for row in result.stdout.splitlines():
        parts = row.strip().split(None, 1)
        if len(parts) == 2 and Path(parts[1]).name == "For AI":
            try:
                pid = int(parts[0])
            except ValueError:
                continue
            if pid != os.getpid():
                pids.append(pid)
    return pids


def normalized(text: str) -> str:
    return " ".join(text.split()).casefold()


def update_store(
    path: Path,
    *,
    note_id: str,
    match_text: str | None = None,
    line_number: int | None = None,
    all_duplicates: bool = False,
    checked: bool = True,
    completion_note: str = "",
    app_running=for_ai_pids,
    runtime_dir: Path = RUNTIME,
) -> dict:
    if (match_text is None) == (line_number is None):
        raise ValueError("provide exactly one of match_text or line_number")
    if not re.fullmatch(r"[A-Za-z0-9_-]{3,96}", note_id):
        raise ValueError("invalid note ID")
    if len(completion_note) > 120 or "\n" in completion_note or "\r" in completion_note:
        raise ValueError("completion note must be one line of at most 120 characters")

    runtime_dir.mkdir(parents=True, exist_ok=True)
    lock_path = runtime_dir / "local-todo-write.lock"
    with lock_path.open("a") as lock:
        try:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise RuntimeError("another local TODO write is in progress") from exc

        original = path.read_bytes()
        store = plistlib.loads(original)
        raw_notes = store.get(NOTES_KEY)
        if not isinstance(raw_notes, str):
            raise ValueError("local For AI notes are missing or have an unsupported format")
        notes = json.loads(raw_notes)
        if not isinstance(notes, list):
            raise ValueError("local For AI notes are malformed")
        note = next((item for item in notes if isinstance(item, dict) and item.get("id") == note_id), None)
        if note is None or not isinstance(note.get("body"), str):
            raise ValueError("local note not found or malformed")

        raw_lines = note["body"].splitlines(keepends=True)
        lines, endings = [], []
        for raw_line in raw_lines:
            ending = re.search(r"(\r\n|\r|\n)$", raw_line)
            line_ending = ending.group(1) if ending else ""
            lines.append(raw_line[:-len(line_ending)] if line_ending else raw_line)
            endings.append(line_ending)
        matches = []
        needle = normalized(match_text) if match_text is not None else None
        if line_number is not None:
            if line_number < 1 or line_number > len(lines):
                raise ValueError("line number is outside the note")
            candidates = [(line_number - 1, lines[line_number - 1])]
        else:
            candidates = list(enumerate(lines))
        for index, line in candidates:
            parsed = CHECKLIST.match(line)
            if not parsed:
                continue
            text = parsed.group(4)
            if needle is None or needle in normalized(text):
                matches.append((index, parsed, normalized(text)))
        if not matches:
            raise ValueError("no matching checklist item in the current local note")
        exact = [item for item in matches if item[2] == needle] if needle is not None else []
        chosen = exact or matches
        if len(chosen) > 1:
            if not all_duplicates or len({item[2] for item in chosen}) != 1:
                raise ValueError("multiple checklist matches; use line_number or all_duplicates")

        suffix = f" ({completion_note.strip()})" if completion_note.strip() else ""
        changed = []
        for index, parsed, _ in chosen:
            mark = "x" if checked else " "
            text = parsed.group(4)
            if checked and suffix and suffix not in text:
                text = text.rstrip() + suffix
            new_line = f"{parsed.group(1)}[{mark}]{parsed.group(3)}{text}"
            if lines[index] != new_line:
                changed.append(index)
                lines[index] = new_line
        if not changed:
            return {"updated": False, "alreadyInState": True, "noteId": note_id, "changedCount": 0}

        pids = app_running()
        if pids:
            raise RuntimeError(f"For AI is running (PID {pids[0]}); save and close it before local plist writes")
        note["body"] = "".join(line + ending for line, ending in zip(lines, endings))
        note["updatedAt"] = datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")
        note["lastModifiedByPlatform"] = "mac"
        store[NOTES_KEY] = json.dumps(notes, ensure_ascii=False, separators=(",", ":"))

        if path.read_bytes() != original:
            raise RuntimeError("For AI preferences changed during the update; nothing was written")
        pids = app_running()
        if pids:
            raise RuntimeError(f"For AI started during the update (PID {pids[0]}); nothing was written")

        encoded = plistlib.dumps(store, fmt=plistlib.FMT_BINARY, sort_keys=False)
        mode = stat.S_IMODE(path.stat().st_mode)
        fd, temp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
        try:
            os.fchmod(fd, mode)
            with os.fdopen(fd, "wb") as temp:
                temp.write(encoded)
                temp.flush()
                os.fsync(temp.fileno())
            if path.read_bytes() != original or app_running():
                raise RuntimeError("For AI preferences or process state changed; nothing was written")
            os.replace(temp_name, path)
            dir_fd = os.open(path.parent, os.O_RDONLY)
            try:
                os.fsync(dir_fd)
            finally:
                os.close(dir_fd)
        finally:
            if os.path.exists(temp_name):
                os.unlink(temp_name)

        persisted = plistlib.loads(path.read_bytes())
        saved_notes = json.loads(persisted[NOTES_KEY])
        saved = next((item for item in saved_notes if item.get("id") == note_id), None)
        if not saved or saved.get("body") != note["body"]:
            raise RuntimeError("local TODO write readback did not match")
        return {
            "updated": True,
            "noteId": note_id,
            "changedCount": len(changed),
            "storeSha256": hashlib.sha256(path.read_bytes()).hexdigest(),
            "source": "local",
        }


def main() -> int:
    parser = argparse.ArgumentParser(description="Update one checklist item in For AI's Mac-local notes")
    parser.add_argument("--note", required=True)
    selector = parser.add_mutually_exclusive_group(required=True)
    selector.add_argument("--match")
    selector.add_argument("--line", type=int)
    parser.add_argument("--all-duplicates", action="store_true")
    parser.add_argument("--uncheck", action="store_true")
    parser.add_argument("--note-text", default="")
    args = parser.parse_args()
    try:
        result = update_store(
            PREFS,
            note_id=args.note,
            match_text=args.match,
            line_number=args.line,
            all_duplicates=args.all_duplicates,
            checked=not args.uncheck,
            completion_note=args.note_text,
        )
        print(json.dumps(result, ensure_ascii=False))
        return 0
    except (OSError, ValueError, RuntimeError, json.JSONDecodeError, plistlib.InvalidFileException) as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False))
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
