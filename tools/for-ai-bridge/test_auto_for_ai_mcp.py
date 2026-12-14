#!/usr/bin/env python3
"""Unit tests for Auto For AI MCP server, pause/resume persistence, and OnlyChat gate."""

import argparse
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

BRIDGE_DIR = Path(__file__).resolve().parent
if str(BRIDGE_DIR) not in sys.path:
    sys.path.insert(0, str(BRIDGE_DIR))

import auto_for_ai_mcp as mcp_mod
import auto_for_ai_state as state_mod
import for_ai_onlychat_sync as sync_mod


class AutoForAiMcpTests(unittest.TestCase):
    def test_pause_persists_and_blocks_sync_until_resumed(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_file = Path(tmp) / "auto_for_ai_state.json"
            cfg_file = Path(tmp) / "auto_for_ai_config.json"
            with mock.patch.dict(
                os.environ,
                {"FOR_AI_AUTO_STATE_FILE": str(state_file), "FOR_AI_AUTO_CONFIG_FILE": str(cfg_file)},
            ):
                state_mod.update_auto_for_ai_config({"executionMode": "onlychat"}, actor="test")
                state_mod.set_onlychat_paused(True, reason="user pause", actor="test")
                pause_resp = mcp_mod.handle_rpc_message({
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "tools/call",
                    "params": {"name": "auto_for_ai_pause", "arguments": {"reason": "user pause"}},
                })
                payload = json.loads(pause_resp["result"]["content"][0]["text"])
                self.assertTrue(payload["paused"])
                self.assertTrue(state_mod.read_auto_for_ai_state()["paused"])

                # run_sync must stay paused and NOT call BlueCloud or OnlyChat
                args = argparse.Namespace(
                    dry_run=False,
                    once=True,
                    onlychat_url=None,
                    state_file=str(Path(tmp) / "sync_state.json"),
                    min_chars=15,
                    idle_seconds=0,
                    max_batch=5,
                    boot_onlychat=False,
                    require_onlychat=True,
                    baseline_only=False,
                    force=False,
                    skip_stage1=False,
                )
                buf = io.StringIO()
                with mock.patch.object(sync_mod, "discover_bluecloud_token") as bc_mock, \
                     redirect_stdout(buf):
                    rc = sync_mod.run_sync(args)
                self.assertEqual(rc, 0)
                bc_mock.assert_not_called()
                out = json.loads(buf.getvalue())
                self.assertTrue(out["paused"])
                self.assertEqual(out["skippedReason"], "onlychat_paused")

                # Resume via MCP (must not unpause OnlyChat)
                with mock.patch.object(sync_mod, "discover_onlychat_endpoint", return_value=None):
                    res_resp = mcp_mod.handle_rpc_message({
                        "jsonrpc": "2.0",
                        "id": 2,
                        "method": "tools/call",
                        "params": {"name": "auto_for_ai_resume", "arguments": {}},
                    })
                res_payload = json.loads(res_resp["result"]["content"][0]["text"])
                self.assertFalse(res_payload["paused"])
                self.assertTrue(res_payload["onlyChatPaused"])
                self.assertFalse(res_payload["onlyChatRunning"])

    def test_sync_skips_when_onlychat_not_running_in_background(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_file = Path(tmp) / "auto_for_ai_state.json"
            cfg_file = Path(tmp) / "auto_for_ai_config.json"
            with mock.patch.dict(
                os.environ,
                {"FOR_AI_AUTO_STATE_FILE": str(state_file), "FOR_AI_AUTO_CONFIG_FILE": str(cfg_file)},
            ):
                state_mod.update_auto_for_ai_config({"executionMode": "onlychat"}, actor="test")
                state_mod.set_onlychat_paused(False, actor="test")
                args = argparse.Namespace(
                    dry_run=False,
                    once=True,
                    onlychat_url=None,
                    state_file=str(Path(tmp) / "sync_state.json"),
                    min_chars=15,
                    idle_seconds=0,
                    max_batch=5,
                    boot_onlychat=False,
                    require_onlychat=True,
                    baseline_only=False,
                    force=False,
                    skip_stage1=False,
                )
                buf = io.StringIO()
                with mock.patch.object(sync_mod, "discover_onlychat_endpoint", return_value=None), \
                     mock.patch.object(sync_mod, "discover_bluecloud_token") as bc_mock, \
                     redirect_stdout(buf):
                    rc = sync_mod.run_sync(args)
                self.assertEqual(rc, 0)
                bc_mock.assert_not_called()
                out = json.loads(buf.getvalue())
                self.assertFalse(out["onlyChatRunning"])
                self.assertEqual(out["skippedReason"], "onlychat_not_running")

    def test_mcp_initialize_list_and_status(self):
        init_resp = mcp_mod.handle_rpc_message({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
        self.assertEqual(init_resp["result"]["serverInfo"]["name"], "auto-for-ai")

        list_resp = mcp_mod.handle_rpc_message({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        names = {t["name"] for t in list_resp["result"]["tools"]}
        self.assertIn("auto_for_ai_status", names)
        self.assertIn("auto_for_ai_pause", names)
        self.assertIn("auto_for_ai_resume", names)
        self.assertIn("auto_for_ai_tasks_list", names)
        self.assertIn("auto_for_ai_mark_item", names)

        with tempfile.TemporaryDirectory() as tmp:
            state_file = Path(tmp) / "auto_for_ai_state.json"
            cfg_file = Path(tmp) / "auto_for_ai_config.json"
            with mock.patch.dict(
                os.environ,
                {"FOR_AI_AUTO_STATE_FILE": str(state_file), "FOR_AI_AUTO_CONFIG_FILE": str(cfg_file)},
            ), \
                 mock.patch.object(sync_mod, "discover_onlychat_endpoint", return_value=None), \
                 mock.patch.object(mcp_mod.doctor_mod, "check_storage_guard", return_value={"severity": "ok", "freeGiB": 35.0}):
                st_resp = mcp_mod.handle_rpc_message({
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {"name": "auto_for_ai_status", "arguments": {}},
                })
                st = json.loads(st_resp["result"]["content"][0]["text"])
                self.assertFalse(st["onlyChatRunning"])
                self.assertFalse(st["paused"])
                self.assertTrue(st["onlyChatPaused"])
                self.assertTrue(st["canRun"])
                self.assertIsNone(st["waitingReason"])


    def test_configure_session_mode_and_difficulty_tiers(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cfg_file = Path(tmp) / "auto_for_ai_config.json"
            prev = os.environ.get("FOR_AI_AUTO_CONFIG_FILE")
            os.environ["FOR_AI_AUTO_CONFIG_FILE"] = str(cfg_file)
            try:
                with mock.patch.object(mcp_mod.sync_mod, "discover_onlychat_endpoint", return_value=None):
                    res = mcp_mod.tool_auto_for_ai_configure({
                        "sessionMode": "per_feature",
                        "defaultDifficulty": "medium",
                        "defaultModel": "gpt-4o-mini",
                        "difficultyTiers": {
                            "low": {"tierId": "local-fast", "model": "qwen2.5:3b"},
                            "high": {"tierId": "pro-tier", "model": "claude-sonnet-4"},
                        },
                        "actor": "claude-chat",
                    })
                    self.assertTrue(res["ok"])
                    self.assertTrue(res["updated"])
                    self.assertEqual(res["config"]["sessionMode"], "per_feature")
                    self.assertEqual(res["config"]["defaultDifficulty"], "medium")
                    self.assertEqual(res["config"]["defaultModel"], "gpt-4o-mini")
                    self.assertEqual(res["config"]["difficultyTiers"]["low"]["model"], "qwen2.5:3b")
                    self.assertEqual(res["config"]["difficultyTiers"]["high"]["tierId"], "pro-tier")

                    read_res = mcp_mod.tool_auto_for_ai_configure({})
                    self.assertTrue(read_res["ok"])
                    self.assertFalse(read_res["updated"])
                    self.assertEqual(read_res["config"]["defaultModel"], "gpt-4o-mini")
            finally:
                if prev is None:
                    os.environ.pop("FOR_AI_AUTO_CONFIG_FILE", None)
                else:
                    os.environ["FOR_AI_AUTO_CONFIG_FILE"] = prev

    def test_agent_mode_status_resume_and_sync_without_onlychat(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            state_file = Path(tmp) / "auto_for_ai_state.json"
            cfg_file = Path(tmp) / "auto_for_ai_config.json"
            fake_ledger = {
                "counts": {"pendingNotes": 1, "pendingHandoffs": 0},
                "notes": [
                    {
                        "id": "note-1",
                        "title": "Pomodoro Fix",
                        "project": "pomodoro",
                        "status": "pending",
                        "urgent": True,
                        "pendingMacItems": ["Fix timer edge case"],
                        "updatedAt": "2026-12-13T00:00:00Z",
                    }
                ],
                "handoffs": [],
            }
            fake_notes_sync = {
                "notes": [{"id": "note-1", "title": "Pomodoro Fix", "body": "- [ ] Fix timer edge case"}]
            }
            with mock.patch.dict(
                os.environ,
                {"FOR_AI_AUTO_STATE_FILE": str(state_file), "FOR_AI_AUTO_CONFIG_FILE": str(cfg_file)},
            ), \
                 mock.patch.object(mcp_mod.sync_mod, "discover_onlychat_endpoint", return_value=None), \
                 mock.patch.object(mcp_mod.doctor_mod, "check_storage_guard", return_value={"severity": "ok", "freeGiB": 50.0}), \
                 mock.patch.object(mcp_mod.doctor_mod, "sync_task_ledger", return_value=fake_ledger), \
                 mock.patch.object(mcp_mod.sync_mod, "discover_bluecloud_token", return_value="tok"), \
                 mock.patch.object(mcp_mod.sync_mod, "api_request", return_value=fake_notes_sync), \
                 mock.patch.object(mcp_mod.hygiene_mod, "cleanup_notes", return_value={"ok": True}):
                cfg_res = mcp_mod.tool_auto_for_ai_configure({"executionMode": "agent", "agentRunner": "mcp_self"})
                self.assertEqual(cfg_res["config"]["executionMode"], "agent")
                self.assertEqual(cfg_res["config"]["agentRunner"], "mcp_self")

                st = mcp_mod.tool_auto_for_ai_status({})
                self.assertEqual(st["executionMode"], "agent")
                self.assertEqual(st["effectiveMode"], "agent")
                self.assertFalse(st["onlyChatRequired"])
                self.assertTrue(st["canRun"])
                self.assertIsNone(st["waitingReason"])

                res = mcp_mod.tool_auto_for_ai_resume({})
                self.assertTrue(res["canRun"])
                self.assertFalse(res["onlyChatRequired"])
                self.assertIn("AI Agent 모드", res["message"])

                sync_res = mcp_mod.tool_auto_for_ai_sync_once({})
                self.assertTrue(sync_res["ok"])
                self.assertEqual(sync_res["effectiveMode"], "agent")
                self.assertFalse(sync_res["onlyChatRequired"])
                self.assertEqual(len(sync_res["agentTasks"]), 1)
                self.assertEqual(sync_res["agentTasks"][0]["noteId"], "note-1")

                next_res = mcp_mod.tool_auto_for_ai_agent_next({})
                self.assertTrue(next_res["ok"])
                self.assertEqual(next_res["tasks"][0]["pendingMacItems"], ["Fix timer edge case"])

                run_self = mcp_mod.tool_auto_for_ai_agent_run({"runner": "mcp_self"})
                self.assertTrue(run_self["ok"])
                self.assertFalse(run_self["dispatched"])
                self.assertIn("Fix timer edge case", run_self["prompt"])

                with mock.patch.object(
                    mcp_mod,
                    "_detect_agent_runners",
                    return_value={"mcp_self": True, "codex": True, "claude": False, "dsh": False, "gemini": False, "paths": {"codex": "/opt/homebrew/bin/codex"}},
                ), mock.patch.object(
                    mcp_mod.subprocess,
                    "run",
                    return_value=mock.MagicMock(returncode=0, stdout="done", stderr=""),
                ) as sub_mock:
                    run_cli = mcp_mod.tool_auto_for_ai_agent_run({"runner": "codex"})
                    self.assertTrue(run_cli["ok"])
                    self.assertTrue(run_cli["dispatched"])
                    self.assertEqual(run_cli["execution"]["runner"], "codex")
                    sub_mock.assert_called_once()

    def test_auto_mode_switches_to_agent_when_onlychat_down(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            state_file = Path(tmp) / "auto_for_ai_state.json"
            cfg_file = Path(tmp) / "auto_for_ai_config.json"
            with mock.patch.dict(
                os.environ,
                {"FOR_AI_AUTO_STATE_FILE": str(state_file), "FOR_AI_AUTO_CONFIG_FILE": str(cfg_file)},
            ), \
                 mock.patch.object(mcp_mod.doctor_mod, "check_storage_guard", return_value={"severity": "ok", "freeGiB": 50.0}):
                mcp_mod.tool_auto_for_ai_configure({"executionMode": "auto"})
                with mock.patch.object(mcp_mod.sync_mod, "discover_onlychat_endpoint", return_value=None):
                    st_down = mcp_mod.tool_auto_for_ai_status({})
                    self.assertEqual(st_down["effectiveMode"], "agent")
                    self.assertTrue(st_down["canRun"])
                with mock.patch.object(mcp_mod.sync_mod, "discover_onlychat_endpoint", return_value="http://127.0.0.1:43123"), \
                     mock.patch.object(mcp_mod, "_onlychat_json", return_value={"ok": True}):
                    st_up = mcp_mod.tool_auto_for_ai_status({})
                    self.assertEqual(st_up["effectiveMode"], "agent")
                    self.assertTrue(st_up["onlyChatBridgingDisabled"])
                    self.assertTrue(st_up["canRun"])

    def test_agent_run_opens_new_antigravity_chat(self) -> None:
        fake_ledger = {
            "notes": [
                {
                    "id": "n-ag",
                    "title": "New Chat Task",
                    "project": "memosquare",
                    "body": "- [ ] Test new chat",
                    "pendingMacItems": ["Test new chat"],
                    "pendingMacCount": 1,
                }
            ],
            "handoffs": [],
        }

        class FakeResp:
            def __enter__(self):
                return self

            def __exit__(self, exc_type, exc, tb):
                return False

            def read(self):
                return b'{"conversation": {"conversationId": "conv-123", "title": "Auto For AI: New Chat Task"}}'

        with tempfile.TemporaryDirectory() as tmp:
            state_file = Path(tmp) / "auto_for_ai_state.json"
            cfg_file = Path(tmp) / "auto_for_ai_config.json"
            with mock.patch.dict(
                os.environ,
                {
                    "FOR_AI_AUTO_STATE_FILE": str(state_file),
                    "FOR_AI_AUTO_CONFIG_FILE": str(cfg_file),
                    "ANTIGRAVITY_LS_ADDRESS": "127.0.0.1:19999",
                    "ANTIGRAVITY_CSRF_TOKEN": "tok-abc",
                    "ANTIGRAVITY_PROJECT_ID": "proj-1",
                },
            ), \
                 mock.patch.object(mcp_mod.doctor_mod, "sync_task_ledger", return_value=fake_ledger), \
                 mock.patch("urllib.request.urlopen", return_value=FakeResp()) as url_mock:
                res = mcp_mod.tool_auto_for_ai_agent_run({"runner": "antigravity", "model": "flash"})
                self.assertTrue(res["ok"])
                self.assertTrue(res["dispatched"])
                self.assertEqual(res["execution"]["runner"], "antigravity")
                self.assertTrue(res["execution"]["newChat"])
                self.assertEqual(res["execution"]["conversationId"], "conv-123")
                self.assertTrue(
                    any(
                        "ConversationService/CreateConversation" in call.args[0].full_url
                        for call in url_mock.call_args_list
                    )
                )

    def test_agent_next_how_to_proceed_includes_exact_create_conversation_contract(self):
        fake_collected = {
            "counts": {"notesTotal": 1, "notesPending": 1, "notesRunning": 0, "notesCompleted": 0, "notesFailed": 0, "handoffsPending": 0},
            "tasks": [{"noteId": "n1", "title": "Doctor AI", "pendingMacItems": ["Item 1"]}],
            "handoffs": [],
        }
        with tempfile.TemporaryDirectory() as tmp:
            state_file = Path(tmp) / "auto_for_ai_state.json"
            cfg_file = Path(tmp) / "auto_for_ai_config.json"
            with mock.patch.dict(
                os.environ,
                {
                    "FOR_AI_AUTO_STATE_FILE": str(state_file),
                    "FOR_AI_AUTO_CONFIG_FILE": str(cfg_file),
                },
            ), mock.patch.object(mcp_mod, "_collect_agent_tasks", return_value=fake_collected), \
                 mock.patch.object(mcp_mod, "tool_auto_for_ai_normalize_inputs", return_value={"normalizedNotesCount": 0, "totalConvertedItems": 0}):
                res = mcp_mod.tool_auto_for_ai_agent_next({"project": "doctor", "durationMinutes": 15, "ignorePaused": True})
                self.assertTrue(res["ok"])
                self.assertEqual(res["remainingSeconds"], 900)
                policy = res["howToProceed"]
                self.assertIn("/product.v1.ConversationService/CreateConversation", policy)
                self.assertIn("x-antigravity-csrf-token", policy)
                self.assertIn("Connect-Protocol-Version: 1", policy)
                self.assertIn('"prompt": [{"text":', policy)

    def test_detect_and_normalize_user_added_inputs(self) -> None:
        body = (
            "# 2 For AI\n"
            "<!-- metadata -->\n"
            "- [x] Done item\n"
            "- [ ] Existing todo\n"
            "\n"
            "사용자가 새로 추가한 요청 1\n"
            "- 일반 불릿 요청 2\n"
            "1. 번호 리스트 요청 3\n"
            "```python\n"
            "print('ignore code')\n"
            "```\n"
        )
        detected = mcp_mod._detect_user_added_inputs(body)
        self.assertEqual(
            [d["text"] for d in detected],
            ["사용자가 새로 추가한 요청 1", "일반 불릿 요청 2", "번호 리스트 요청 3"],
        )
        normalized, converted = mcp_mod._normalize_user_added_inputs(body)
        self.assertEqual(len(converted), 3)
        self.assertIn("- [ ] 사용자가 새로 추가한 요청 1", normalized)
        self.assertIn("- [ ] 일반 불릿 요청 2", normalized)
        self.assertIn("- [ ] 번호 리스트 요청 3", normalized)
        self.assertIn("- [x] Done item", normalized)
        self.assertIn("print('ignore code')", normalized)
        # Re-running detection on normalized body should find 0 unstructured inputs
        self.assertEqual(mcp_mod._detect_user_added_inputs(normalized), [])

    def test_tool_auto_for_ai_normalize_inputs_dry_run_and_apply(self) -> None:
        fake_notes = {
            "notes": [
                {
                    "id": "n1",
                    "title": "2 For AI",
                    "project": "doctor",
                    "body": "# Plan\n- [ ] Existing\n새로 추가된 기능\n",
                }
            ]
        }
        with tempfile.TemporaryDirectory() as home, \
             mock.patch.dict(os.environ, {"HOME": home}), \
             mock.patch.object(mcp_mod.sync_mod, "discover_bluecloud_token", return_value="tok"), \
             mock.patch.object(mcp_mod.sync_mod, "api_request", return_value=fake_notes) as api_mock, \
             mock.patch.object(mcp_mod.doctor_mod, "sync_task_ledger", return_value={}):
            dry = mcp_mod.tool_auto_for_ai_normalize_inputs({"dryRun": True})
            self.assertTrue(dry["ok"])
            self.assertTrue(dry["dryRun"])
            self.assertEqual(dry["totalConvertedItems"], 1)
            self.assertEqual(api_mock.call_count, 1)  # GET only

            applied = mcp_mod.tool_auto_for_ai_normalize_inputs({"dryRun": False})
            self.assertTrue(applied["ok"])
            self.assertFalse(applied["dryRun"])
            self.assertEqual(applied["totalConvertedItems"], 1)
            self.assertEqual(api_mock.call_count, 3)  # GET + GET + POST

    def test_agent_next_does_not_start_when_startup_check_fails(self) -> None:
        with mock.patch.object(mcp_mod, "tool_auto_for_ai_normalize_inputs", side_effect=RuntimeError("x")), \
             mock.patch.object(mcp_mod, "_collect_agent_tasks") as collect:
            res = mcp_mod.tool_auto_for_ai_agent_next({"ignorePaused": True})
        self.assertFalse(res["ok"])
        collect.assert_not_called()

    def test_metadata_lines_are_not_tasks(self) -> None:
        self.assertEqual(mcp_mod._detect_user_added_inputs("**대상 앱**: `aieb`\n| a | b |\n"), [])

    def test_auto_for_ai_footer_box_is_not_converted_to_checklist(self) -> None:
        body = (
            "# Plan\n"
            "- [x] Done item\n"
            "\n"
            "─── 🤖 Auto FOR AI 처리 현황 ───\n"
            "상태: 🔄 진행중\n"
            "모델/실행: gpt-5.3\n"
            "─────────────────────────────\n"
            "[Auto FOR AI 상태] Mac 완료 (Windows 대기)\n"
            "상태: ⚠️ 검토필요 | 프로젝트: only_chat\n"
            "모델/실행: gpt-5.3\n"
            "비고: 테스트\n"
        )
        self.assertEqual(mcp_mod._detect_user_added_inputs(body), [])
        normalized, converted = mcp_mod._normalize_user_added_inputs(body)
        self.assertEqual(converted, [])
        self.assertEqual(normalized, body)

    def test_checkbox_wrapped_auto_for_ai_footer_box_is_ignored(self) -> None:
        body = (
            "# Plan\n"
            "- [x] Done item\n"
            "\n"
            "- [ ] ─── 🤖 Auto FOR AI 처리 현황 ───\n"
            "상태: 🔄 진행중\n"
            "모델/실행: gpt-5.3\n"
            "─────────────────────────────\n"
        )
        self.assertEqual(mcp_mod._detect_user_added_inputs(body), [])

    def test_agent_next_schema_includes_duration_and_deadline(self) -> None:
        tool = next(t for t in mcp_mod.TOOLS if t["name"] == "auto_for_ai_agent_next")
        props = tool["inputSchema"]["properties"]
        self.assertIn("durationMinutes", props)
        self.assertIn("deadlineMs", props)

    def test_agent_next_returns_codex_how_to_proceed_when_client_is_codex(self) -> None:
        fake_collected = {
            "counts": {"notesTotal": 1, "notesPending": 1, "notesRunning": 0, "notesCompleted": 0, "notesFailed": 0, "handoffsPending": 0},
            "tasks": [{"noteId": "n1", "title": "Doctor AI", "pendingMacItems": ["Item 1"]}],
            "handoffs": [],
        }
        with tempfile.TemporaryDirectory() as tmp:
            state_file = Path(tmp) / "auto_for_ai_state.json"
            cfg_file = Path(tmp) / "auto_for_ai_config.json"
            env = {k: v for k, v in os.environ.items() if k not in ("ANTIGRAVITY_LS_ADDRESS", "ANTIGRAVITY_CSRF_TOKEN")}
            env["FOR_AI_AUTO_STATE_FILE"] = str(state_file)
            env["FOR_AI_AUTO_CONFIG_FILE"] = str(cfg_file)
            try:
                mcp_mod.handle_rpc_message({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"clientInfo": {"name": "codex-mcp-client"}}})
                with mock.patch.dict(os.environ, env, clear=True), \
                     mock.patch.object(mcp_mod, "_collect_agent_tasks", return_value=fake_collected), \
                     mock.patch.object(mcp_mod, "tool_auto_for_ai_normalize_inputs", return_value={"normalizedNotesCount": 0, "totalConvertedItems": 0}):
                    res = mcp_mod.tool_auto_for_ai_agent_next({"project": "doctor", "durationMinutes": 180, "ignorePaused": True})
                    self.assertTrue(res["ok"])
                    self.assertEqual(res["clientHost"], "codex")
                    self.assertEqual(res["remainingSeconds"], 10800)
                    self.assertIn("codex-slice run", res["howToProceed"])
                    self.assertNotIn("/product.v1.ConversationService/CreateConversation", res["howToProceed"])
            finally:
                mcp_mod._CLIENT_INFO.clear()

    def test_mcp_resume_does_not_unpause_onlychat_and_auto_mode_never_bridges(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            state_file = Path(tmp) / "auto_for_ai_state.json"
            cfg_file = Path(tmp) / "auto_for_ai_config.json"
            with mock.patch.dict(
                os.environ,
                {"FOR_AI_AUTO_STATE_FILE": str(state_file), "FOR_AI_AUTO_CONFIG_FILE": str(cfg_file)},
                clear=False,
            ):
                state_mod.set_auto_for_ai_paused(True, reason="test", actor="user")
                state_mod.set_onlychat_paused(True, reason="onlychat_paused", actor="user")
                state_mod.update_auto_for_ai_config({"executionMode": "auto"}, actor="test")

                with mock.patch.object(sync_mod, "discover_onlychat_endpoint", return_value="http://127.0.0.1:8899"):
                    resumed = mcp_mod.tool_auto_for_ai_resume({"actor": "mcp_agent"})
                    self.assertFalse(resumed["paused"])
                    self.assertTrue(resumed["onlyChatPaused"])
                    self.assertEqual(resumed["effectiveMode"], "agent")
                    self.assertFalse(resumed["onlyChatRequired"])

                    status = mcp_mod.tool_auto_for_ai_status({})
                    self.assertFalse(status["paused"])
                    self.assertTrue(status["onlyChatPaused"])
                    self.assertTrue(status["onlyChatBridgingDisabled"])
                    self.assertEqual(status["effectiveMode"], "agent")

    def test_selah_filters_return_active_tagged_feedback_and_exclude_prose_and_deleted(self) -> None:
        deleted_id = "3225a3ae-9385-46fc-bf2f-caccaf6e78c6"
        raw_notes_payload = {
            "notes": [
                {
                    "id": "n-selah-ios",
                    "title": "iOS 묵상 피드백",
                    "body": (
                        "<!-- for_ai_os_status: win=true, mac=false -->\n"
                        "- **대상 앱**: `selah`\n"
                        "## 📱 iOS 할 일 [iOS]\n"
                        "- [ ] Selah iOS 음성 재생 버그 수정\n"
                        "사용자가 새로 적은 iOS 묵상 개선 요청\n"
                    ),
                    "updatedAt": "2026-12-14T01:00:00Z",
                },
                {
                    "id": "n-aieb-related-selah",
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
                    "id": "n-prose-mention",
                    "title": "For AI 일반 메모",
                    "body": (
                        "<!-- for_ai_os_status: win=true, mac=false -->\n"
                        "- **대상 앱**: `for_ai`\n"
                        "## 🍎 Mac 할 일 [Mac]\n"
                        "- [ ] Selah 앱에서 봤던 폰트 UI 참고하기\n"
                    ),
                    "updatedAt": "2026-12-14T03:00:00Z",
                },
                {
                    "id": deleted_id,
                    "title": "Selah 삭제된 피드백",
                    "body": "- **대상 앱**: `selah`\n## 📱 iOS 할 일 [iOS]\n- [ ] 삭제된 항목\n자유 텍스트\n",
                    "updatedAt": "2026-12-10T00:00:00Z",
                },
            ],
            "deletedIds": [{"id": deleted_id, "deletedAt": "2026-12-12T00:00:00Z"}],
        }
        raw_handoffs = [
            {
                "id": "h-selah",
                "title": "[1단계 · Mac/iOS] iOS 묵상 피드백",
                "project": "selah",
                "status": "pending",
                "targetPlatform": "mac",
            },
            {
                "id": "h-selah-deleted",
                "title": "삭제된 Selah 핸드오프",
                "project": "selah",
                "noteId": deleted_id,
                "status": "pending",
                "updatedAt": "2026-12-10T00:00:00Z",
            },
        ]
        built_ledger = mcp_mod.doctor_mod.build_task_ledger(
            raw_notes_payload["notes"],
            raw_handoffs,
            feedback_status={"activeNoteIds": []},
            deleted_ids=raw_notes_payload["deletedIds"],
            now_ms=1000,
        )

        with mock.patch.object(mcp_mod.doctor_mod, "sync_task_ledger", return_value=built_ledger), \
             mock.patch.object(mcp_mod.sync_mod, "discover_bluecloud_token", return_value="tok"), \
             mock.patch.object(mcp_mod.sync_mod, "api_request", return_value=raw_notes_payload):
            listed = mcp_mod.tool_auto_for_ai_tasks_list({"project": "selah"})
            self.assertTrue(listed["ok"])
            self.assertEqual([n["id"] for n in listed["notes"]], ["n-aieb-related-selah", "n-selah-ios"])
            self.assertEqual(listed["notes"][1]["project"], "selah")
            self.assertEqual(listed["notes"][0]["project"], "aieb")
            self.assertIn("selah", listed["notes"][0]["relatedProjects"])
            self.assertEqual([h["id"] for h in listed["handoffs"]], ["h-selah"])

            collected = mcp_mod._collect_agent_tasks(project_filter="selah", limit=10, include_body=True)
            self.assertEqual(
                {t["noteId"] for t in collected["tasks"]},
                {"n-selah-ios", "n-aieb-related-selah"},
            )
            self.assertEqual([h["id"] for h in collected["handoffs"]], ["h-selah"])

            normalized = mcp_mod.tool_auto_for_ai_normalize_inputs({"project": "selah", "dryRun": True})
            self.assertTrue(normalized["ok"])
            self.assertEqual([r["noteId"] for r in normalized["results"]], ["n-selah-ios"])

    def test_collect_skips_already_failed_mac_notes_and_single_slice_prompt(self) -> None:
        fake_ledger = {
            "notes": [
                {
                    "id": "n-all-failed",
                    "title": "All Failed Urgent",
                    "project": "focus_fence",
                    "status": "pending",
                    "urgent": True,
                    "pendingMacItems": [
                        "Item A [실패: [Mac 건너뜀 2026-12-14] missing repo]",
                        "─── 🤖 Auto FOR AI 처리 현황 ───",
                        "[ ]",
                    ],
                },
                {
                    "id": "n-actionable",
                    "title": "Actionable Note",
                    "project": "memosquare",
                    "status": "pending",
                    "urgent": False,
                    "pendingMacItems": [
                        "Already failed [실패: [Mac 건너뜀 2026-12-14] blocked]",
                        "First real slice",
                        "Second real slice",
                    ],
                },
            ],
            "handoffs": [],
        }
        with mock.patch.object(mcp_mod.doctor_mod, "sync_task_ledger", return_value=fake_ledger), \
             mock.patch.object(mcp_mod.sync_mod, "discover_bluecloud_token", return_value=None):
            collected = mcp_mod._collect_agent_tasks(limit=5, include_body=False)
            self.assertEqual([t["noteId"] for t in collected["tasks"]], ["n-actionable"])
            task = collected["tasks"][0]
            self.assertEqual(task["actionableMacCount"], 2)
            self.assertEqual(task["actionableMacItems"], ["First real slice", "Second real slice"])

            prompt = mcp_mod._build_agent_prompt(task, single_slice=True)
            self.assertIn("single_slice (1 item per session)", prompt)
            self.assertIn("1. [ ] First real slice", prompt)
            self.assertNotIn("Second real slice", prompt)
            self.assertNotIn("Already failed", prompt)

    def test_is_actionable_mac_item_rejects_checkbox_wrapped_metadata_lines(self) -> None:
        self.assertFalse(
            mcp_mod._is_actionable_mac_item(
                "- [ ] 모델/실행: gemini-4-hydrogen-low (run:745b9245) | 갱신: 2026-12-02 14:49 (Windows)"
            )
        )
        self.assertFalse(mcp_mod._is_actionable_mac_item("[ ] 마지막 업데이트: 2026-12-02"))
        self.assertFalse(mcp_mod._is_actionable_mac_item("- [ ] 비고: 대기 중"))
        self.assertTrue(mcp_mod._is_actionable_mac_item("- [ ] 실제 수정 항목"))


if __name__ == "__main__":
    unittest.main()
