#!/usr/bin/env python3
import json
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

BRIDGE_DIR = Path(__file__).resolve().parent
if str(BRIDGE_DIR) not in sys.path:
    sys.path.insert(0, str(BRIDGE_DIR))

import for_ai_auto_doctor as doc_mod


class ForAiAutoDoctorTests(unittest.TestCase):
    def test_ensure_disk_capacity_triggers_spacekeeper_when_low(self):
        calls = []

        def fake_runner(cmd, **_kwargs):
            calls.append(cmd)
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        with mock.patch.object(
            doc_mod,
            "check_storage_guard",
            side_effect=[
                {"severity": "low", "freeGiB": 12.5, "issues": ["low_disk"]},
                {"severity": "ok", "freeGiB": 26.4, "issues": []},
            ],
        ), mock.patch.object(Path, "exists", return_value=True):
            res = doc_mod.ensure_disk_capacity(min_free_gb=20.0, repair=True, runner=fake_runner)

        self.assertTrue(res["ok"])
        self.assertTrue(res["needsReclaim"])
        self.assertTrue(res["reclaimed"])
        self.assertEqual(res["freeBeforeGiB"], 12.5)
        self.assertEqual(res["freeAfterGiB"], 26.4)
        self.assertTrue(any("auto-reclaim" in " ".join(c) for c in calls))

    def test_apply_note_item_status_checks_plain_bullet_and_updates_os_marker(self):
        body = (
            "<!-- for_ai_os_status: win=false, mac=false -->\n"
            "## 🖥️ Windows 할 일 [Windows]\n"
            "- AIEB: 스킬트리 시각화\n"
            "## 🍎 Mac 할 일 [Mac]\n"
            "- [ ] Mac 동기화\n"
        )
        new_body, count = doc_mod.apply_note_item_status(body, "스킬트리", status="completed")
        self.assertEqual(count, 1)
        self.assertIn("- [x] AIEB: 스킬트리 시각화", new_body)
        self.assertIn("<!-- for_ai_os_status: win=true, mac=false -->", new_body)

    def test_apply_note_item_status_records_failure_and_keeps_incomplete(self):
        body = (
            "<!-- for_ai_os_status: win=true, mac=false -->\n"
            "## 🍎 Mac 할 일 [Mac]\n"
            "- [ ] Mac 빌드\n"
        )
        new_body, count = doc_mod.apply_note_item_status(body, "Mac 빌드", status="failed", detail="xcodebuild failed")
        self.assertEqual(count, 1)
        self.assertIn("- [ ] Mac 빌드 [실패: xcodebuild failed]", new_body)
        self.assertIn("<!-- for_ai_os_status: win=true, mac=false -->", new_body)

    def test_build_task_ledger_sorts_urgent_first_and_tracks_failed(self):
        notes = [
            {
                "id": "n_norm",
                "title": "일반 작업",
                "body": "<!-- for_ai_os_status: win=true, mac=false -->\n## 🍎 Mac 할 일 [Mac]\n- [ ] 일반",
            },
            {
                "id": "n_urg",
                "title": "emergency fix",
                "body": "<!-- for_ai_os_status: win=true, mac=false -->\n## 🍎 Mac 할 일 [Mac]\n- [ ] 긴급 [실패: timeout]",
            },
        ]
        ledger = doc_mod.build_task_ledger(notes, [], feedback_status={"activeNoteIds": []}, now_ms=1000)
        self.assertEqual(ledger["notes"][0]["id"], "n_urg")
        self.assertTrue(ledger["notes"][0]["urgent"])
        self.assertEqual(ledger["notes"][0]["status"], "failed")
        self.assertEqual(ledger["counts"]["notesFailed"], 1)
        self.assertEqual(ledger["counts"]["notesPending"], 1)

    def test_human_guided_ready_does_not_hide_open_windows_work(self):
        body = (
            "<!-- for_ai_execution_mode: human_guided_ready -->\n"
            "<!-- for_ai_os_status: win=true, mac=false -->\n"
            "## 🖥️ Windows 할 일 [Windows]\n"
            "- [ ] 아직 처리할 Windows 작업\n"
        )
        ledger = doc_mod.build_task_ledger(
            [{"id": "n_ready", "title": "For AI 점검", "body": body}],
            [],
            feedback_status={"activeNoteIds": []},
            now_ms=1000,
        )

        note = ledger["notes"][0]
        self.assertEqual(note["status"], "pending")
        self.assertEqual(note["dualOsStatus"], "both_pending")
        self.assertFalse(note["windowsDone"])
        self.assertEqual(note["pendingWindowsItems"], ["아직 처리할 Windows 작업"])

    def test_run_direct_fallback_uses_codex_when_agy_fails(self):
        def fake_runner(cmd, **_kwargs):
            if "agy" in cmd[0]:
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="quota reached")
            out_idx = cmd.index("--output-last-message") + 1
            Path(cmd[out_idx]).write_text("DONE_VIA_CODEX", encoding="utf-8")
            return subprocess.CompletedProcess(cmd, 0, stdout="ok", stderr="")

        with mock.patch.object(Path, "exists", return_value=True):
            res = doc_mod.run_direct_fallback("Fix bug", runner=fake_runner)

        self.assertTrue(res["ok"])
        self.assertEqual(res["executor"], "codex")
        self.assertEqual(res["model"], "gpt-6-luna")
        self.assertIn("DONE_VIA_CODEX", res["response"])


    def test_extract_section_items_ignores_auto_for_ai_footer_even_when_checkbox_wrapped(self) -> None:
        body = (
            "## 🍎 Mac / iOS [Mac]\n"
            "- [x] 완료된 항목\n"
            "- [ ] 상태: ⚠️ 검토필요 | 프로젝트: only_chat\n"
            "- [ ] ─── 🤖 Auto FOR AI 처리 현황 ───\n"
            "상태: 🔄 진행중\n"
            "─────────────────────────────\n"
        )
        sections = doc_mod._extract_section_items(body)
        self.assertEqual(
            sections["mac"],
            [{"status": "completed", "text": "완료된 항목"}],
        )
        win_pending, mac_pending = doc_mod.sync_mod.pending_checkbox_sections(body)
        self.assertFalse(win_pending)
        self.assertFalse(mac_pending)

    def test_build_task_ledger_selah_explicit_metadata_excludes_prose_and_deleted(self) -> None:
        deleted_id = "3225a3ae-9385-46fc-bf2f-caccaf6e78c6"
        notes = [
            {
                "id": "n-selah-active",
                "title": "iOS 묵상 피드백",
                "body": (
                    "<!-- for_ai_os_status: win=true, mac=false -->\n"
                    "- **대상 앱**: `selah`\n"
                    "## 📱 iOS 할 일 [iOS]\n"
                    "- [ ] 묵상 화면 폰트 조절 버그 수정\n"
                ),
                "updatedAt": "2026-12-14T01:00:00Z",
            },
            {
                "id": "n-aieb-related",
                "title": "AIEB",
                "body": (
                    "<!-- for_ai_os_status: win=true, mac=false -->\n"
                    "- **대상 앱**: `aieb` (연관: `for_ai`, `selah`)\n"
                    "## 🍎 Mac 할 일 [Mac]\n"
                    "- [ ] 설교 회상 퀴즈 연동\n"
                ),
                "updatedAt": "2026-12-14T02:00:00Z",
            },
            {
                "id": "n-prose-only",
                "title": "일반 메모",
                "body": (
                    "<!-- for_ai_os_status: win=true, mac=false -->\n"
                    "## 🍎 Mac 할 일 [Mac]\n"
                    "- [ ] Selah 앱에서 봤던 폰트 스타일 참고\n"
                    "---\n"
                    "## 📝 원문 (보존)\n"
                    "```text\n"
                    "[project:selah]\n"
                    "```\n"
                ),
                "updatedAt": "2026-12-14T03:00:00Z",
            },
            {
                "id": deleted_id,
                "title": "Selah 삭제된 피드백",
                "body": "- **대상 앱**: `selah`\n## 📱 iOS 할 일 [iOS]\n- [ ] 삭제된 항목\n",
                "updatedAt": "2026-12-10T00:00:00Z",
            },
            {
                "id": "n-selah-deleted-at",
                "title": "Selah deletedAt 피드백",
                "deletedAt": "2026-12-11T00:00:00Z",
                "body": "- **대상 앱**: `selah`\n## 📱 iOS 할 일 [iOS]\n- [ ] deletedAt 항목\n",
            },
        ]
        handoffs = [
            {
                "id": "h-selah-active",
                "title": "Selah iOS 전달",
                "project": "selah",
                "status": "pending",
                "targetPlatform": "mac",
            },
            {
                "id": "h-selah-deleted",
                "title": "삭제된 Selah 전달",
                "project": "selah",
                "noteId": deleted_id,
                "status": "pending",
                "updatedAt": "2026-12-10T00:00:00Z",
            },
        ]
        deleted_ids = [{"id": deleted_id, "deletedAt": "2026-12-12T00:00:00Z"}]
        ledger = doc_mod.build_task_ledger(
            notes,
            handoffs,
            feedback_status={"activeNoteIds": []},
            deleted_ids=deleted_ids,
            now_ms=2000,
        )
        by_id = {n["id"]: n for n in ledger["notes"]}
        self.assertIn("n-selah-active", by_id)
        self.assertIn("n-aieb-related", by_id)
        self.assertIn("n-prose-only", by_id)
        self.assertNotIn(deleted_id, by_id)
        self.assertNotIn("n-selah-deleted-at", by_id)

        self.assertEqual(by_id["n-selah-active"]["project"], "selah")
        self.assertEqual(by_id["n-selah-active"]["relatedProjects"], [])
        self.assertEqual(by_id["n-aieb-related"]["project"], "aieb")
        self.assertEqual(by_id["n-aieb-related"]["relatedProjects"], ["for_ai", "selah"])
        self.assertIsNone(by_id["n-prose-only"]["project"])
        self.assertEqual(by_id["n-prose-only"]["relatedProjects"], [])

        handoff_ids = [h["id"] for h in ledger["handoffs"]]
        self.assertEqual(handoff_ids, ["h-selah-active"])
        self.assertEqual(ledger["handoffs"][0]["project"], "selah")

    def test_apply_note_item_status_accepts_checkbox_prefixed_match(self):
        body = "## 🍎 Mac 할 일 [Mac]\n- [ ] Fix OnlyChat MCP bridge [실패: old error]\n"
        updated, count = doc_mod.apply_note_item_status(
            body,
            "- [ ] Fix OnlyChat MCP bridge",
            status="completed",
            detail="verified",
        )
        self.assertEqual(count, 1)
        self.assertIn("- [x] Fix OnlyChat MCP bridge", updated)
        self.assertNotIn("[실패: old error]", updated)


if __name__ == "__main__":
    unittest.main()
