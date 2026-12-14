#!/usr/bin/env python3
import json
import plistlib
import tempfile
import unittest
from pathlib import Path

from local_todo_write import NOTES_KEY, update_store


class LocalTodoWriteTest(unittest.TestCase):
    def make_store(self, directory: Path, body: str) -> Path:
        path = directory / "prefs.plist"
        path.write_bytes(plistlib.dumps({
            "flutter.bluecloud_token": "keep-this-unmodified",
            NOTES_KEY: json.dumps([{
                "id": "note-1", "title": "RiseSync", "body": body,
                "updatedAt": "2026-12-01T00:00:00Z", "createdAt": "2026-11-01T00:00:00Z",
            }]),
        }, fmt=plistlib.FMT_BINARY))
        return path

    def test_updates_exact_local_item_and_preserves_other_preferences(self):
        with tempfile.TemporaryDirectory(prefix="for-ai-todo-") as temp:
            path = self.make_store(Path(temp), "- [ ] first\n- [ ] second")
            result = update_store(path, note_id="note-1", match_text="first", completion_note="source checked", app_running=lambda: [], runtime_dir=Path(temp) / "runtime")
            self.assertTrue(result["updated"])
            saved = plistlib.loads(path.read_bytes())
            self.assertEqual(saved["flutter.bluecloud_token"], "keep-this-unmodified")
            note = json.loads(saved[NOTES_KEY])[0]
            self.assertEqual(note["body"], "- [x] first (source checked)\n- [ ] second")
            self.assertEqual(note["lastModifiedByPlatform"], "mac")

    def test_ambiguous_matches_do_not_write(self):
        with tempfile.TemporaryDirectory(prefix="for-ai-todo-") as temp:
            path = self.make_store(Path(temp), "- [ ] repeat\n- [ ] repeat")
            before = path.read_bytes()
            with self.assertRaisesRegex(ValueError, "multiple checklist matches"):
                update_store(path, note_id="note-1", match_text="repeat", app_running=lambda: [], runtime_dir=Path(temp) / "runtime")
            self.assertEqual(path.read_bytes(), before)

    def test_running_app_blocks_mutation(self):
        with tempfile.TemporaryDirectory(prefix="for-ai-todo-") as temp:
            path = self.make_store(Path(temp), "- [ ] local item")
            before = path.read_bytes()
            with self.assertRaisesRegex(RuntimeError, "For AI is running"):
                update_store(path, note_id="note-1", line_number=1, app_running=lambda: [788], runtime_dir=Path(temp) / "runtime")
            self.assertEqual(path.read_bytes(), before)

    def test_readback_and_already_checked_are_idempotent(self):
        with tempfile.TemporaryDirectory(prefix="for-ai-todo-") as temp:
            path = self.make_store(Path(temp), "- [ ] local item")
            first = update_store(path, note_id="note-1", match_text="local item", app_running=lambda: [], runtime_dir=Path(temp) / "runtime")
            second = update_store(path, note_id="note-1", match_text="local item", app_running=lambda: [], runtime_dir=Path(temp) / "runtime")
            self.assertTrue(first["updated"])
            self.assertFalse(second["updated"])
            self.assertTrue(second["alreadyInState"])

    def test_preserves_crlf_and_trailing_newline(self):
        with tempfile.TemporaryDirectory(prefix="for-ai-todo-") as temp:
            path = self.make_store(Path(temp), "- [ ] first\r\n- [ ] second\r\n")
            update_store(path, note_id="note-1", match_text="first", app_running=lambda: [], runtime_dir=Path(temp) / "runtime")
            note = json.loads(plistlib.loads(path.read_bytes())[NOTES_KEY])[0]
            self.assertEqual(note["body"], "- [x] first\r\n- [ ] second\r\n")


if __name__ == "__main__":
    unittest.main()
