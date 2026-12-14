#!/usr/bin/env python3
import sys
import unittest
from pathlib import Path
from unittest import mock

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import auto_for_ai_luna_runner as runner  # noqa: E402
import auto_for_ai_mcp as mcp_mod  # noqa: E402


class TestAutoForAiLunaRunner(unittest.TestCase):
    def test_pick_next_slice_skips_blocked_and_metadata_items(self) -> None:
        collected = {
            "tasks": [
                {
                    "noteId": "n1",
                    "title": "Blocked Note",
                    "project": "focus_fence",
                    "pendingMacItems": [
                        "Item A [실패: [Mac 건너뜀 2026-12-14] blocked]",
                        "─── 🤖 Auto FOR AI 처리 현황 ───",
                        "상태: ⚠️ 검토필요",
                        "[ ]",
                    ],
                },
                {
                    "noteId": "n2",
                    "title": "Actionable Note",
                    "project": "for_ai",
                    "pendingMacItems": [
                        "Implement Mac test fix",
                    ],
                },
            ],
            "handoffs": [],
        }
        picked = runner.pick_next_slice(collected)
        self.assertIsNotNone(picked)
        assert picked is not None
        self.assertEqual(picked["kind"], "note_item")
        self.assertEqual(picked["noteId"], "n2")
        self.assertEqual(picked["item"], "Implement Mac test fix")

    def test_pick_next_slice_skips_empty_auto_parity_handoff(self) -> None:
        collected = {
            "tasks": [],
            "handoffs": [
                {
                    "id": "hof_parity",
                    "title": "[Auto Parity] windows 공유 기능 변경 (2개 파일)",
                    "project": "for_ai",
                    "status": "pending",
                    "attachments": [],
                },
                {
                    "id": "hof_real",
                    "title": "[1단계 AI 구조화 · Mac/iOS 전담 전달]",
                    "project": "only_chat",
                    "status": "pending",
                    "instructions": "Run E2E test",
                },
            ],
        }
        with mock.patch.object(runner, "_load_handoff_body", return_value=None):
            picked = runner.pick_next_slice(collected)
        self.assertIsNotNone(picked)
        assert picked is not None
        self.assertEqual(picked["kind"], "handoff")
        self.assertEqual(picked["handoffId"], "hof_real")

    def test_mcp_codex_runner_forwards_model_and_effort(self) -> None:
        with mock.patch.object(
            mcp_mod,
            "_detect_agent_runners",
            return_value={
                "mcp_self": True,
                "codex": True,
                "claude": False,
                "dsh": False,
                "gemini": False,
                "paths": {"codex": "/opt/homebrew/bin/codex"},
            },
        ), mock.patch.object(
            mcp_mod.subprocess,
            "run",
            return_value=mock.MagicMock(returncode=0, stdout="OK", stderr=""),
        ) as sub_mock:
            res = mcp_mod._run_headless_agent(
                "codex",
                "Test prompt",
                model="gpt-5.6-luna",
                effort="medium",
            )
        self.assertTrue(res["ok"])
        cmd = sub_mock.call_args[0][0]
        self.assertIn("-m", cmd)
        self.assertIn("gpt-5.6-luna", cmd)
        self.assertIn('model_reasoning_effort="medium"', cmd)


if __name__ == "__main__":
    unittest.main()
