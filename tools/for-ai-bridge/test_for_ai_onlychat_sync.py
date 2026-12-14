#!/usr/bin/env python3
import argparse
import hashlib
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

BRIDGE_DIR = Path(__file__).resolve().parent
if str(BRIDGE_DIR) not in sys.path:
    sys.path.insert(0, str(BRIDGE_DIR))

import for_ai_onlychat_sync as sync_mod


def _sha(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


class ForAiOnlyChatSyncTests(unittest.TestCase):
    def test_pure_deletion_cleanup_and_checkbox_toggle_ignored(self):
        prev_body = (
            "# 작업 목록\n"
            "- [ ] 기존 기능 개선해줘\n"
            "불필요한 옛날 메모 정리\n"
            "   여백 많은 줄   \n"
        )
        state = {
            "schemaVersion": 2,
            "notes": {
                "n1": {
                    "bodyHash": _sha(prev_body),
                    "dispatchedHash": _sha(prev_body),
                    "lastBody": prev_body,
                    "chunks": sync_mod.split_chunks(prev_body),
                }
            },
            "ackedHandoffs": [],
        }

        # Deletion + whitespace cleanup + [x] completion toggle only
        cleaned_body = "# 작업 목록\n- [x] 기존 기능 개선해줘\n여백 많은 줄"
        meta = {}
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"):
            items, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n1", "title": "Detox", "body": cleaned_body}]},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=1_000_000,
                out_meta=meta,
            )
        self.assertEqual(items, [])
        self.assertIn("n1", meta["baselineUpdates"])
        self.assertEqual(meta["pendingUpdates"], {})

    def test_new_actionable_requirement_waits_for_idle_then_dispatches(self):
        prev_body = "기존 설명 메모입니다."
        new_body = "기존 설명 메모입니다.\n- [ ] 디톡스 유튜브 숏츠 차단 오류도 고쳐줘"
        state = {
            "schemaVersion": 2,
            "notes": {
                "n2": {
                    "bodyHash": _sha(prev_body),
                    "dispatchedHash": _sha(prev_body),
                    "lastBody": prev_body,
                    "chunks": sync_mod.split_chunks(prev_body),
                }
            },
            "ackedHandoffs": [],
        }

        t0 = 10_000_000
        meta1 = {}
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"):
            items1, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n2", "title": "Detox", "body": new_body}]},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=t0,
                out_meta=meta1,
            )
        self.assertEqual(items1, [])
        self.assertIn("n2", meta1["pendingUpdates"])

        # Simulate persisting pendingCandidate into state before 180s
        sync_mod._apply_non_dispatch_state(state, meta1, revision=10)

        meta2 = {}
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"):
            items2, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n2", "title": "Detox", "body": new_body}]},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=t0 + 179_000,
                out_meta=meta2,
            )
        self.assertEqual(items2, [])

        # Once 180 seconds pass without new edits, candidate is emitted
        meta3 = {}
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"):
            items3, snapshots3 = sync_mod.collect_candidates(
                {"notes": [{"id": "n2", "title": "Detox", "body": new_body}]},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=t0 + 181_000,
                out_meta=meta3,
            )
        self.assertEqual(len(items3), 1)
        self.assertEqual(items3[0]["appId"], "detox")
        self.assertIn("n2", snapshots3)

    def test_explicit_trigger_dispatches_immediately(self):
        prev_body = "기본 메모"
        new_body = "기본 메모\n포모도로 알림 소리 수정 ㄱㄱ"
        state = {
            "schemaVersion": 2,
            "notes": {
                "n3": {
                    "bodyHash": _sha(prev_body),
                    "dispatchedHash": _sha(prev_body),
                    "lastBody": prev_body,
                    "chunks": sync_mod.split_chunks(prev_body),
                }
            },
            "ackedHandoffs": [],
        }
        meta = {}
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"):
            items, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n3", "title": "Pomodoro", "body": new_body}]},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=5_000_000,
                out_meta=meta,
            )
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["appId"], "pomodoro")

    def test_already_done_mac_note_skipped_on_mac(self):
        prev_body = "기능 구현 요청"
        done_body = "기능 구현 요청\n[Auto FOR AI 상태] Mac 완료 (Windows 대기)"
        state = {
            "schemaVersion": 2,
            "notes": {
                "n4": {
                    "bodyHash": _sha(prev_body),
                    "lastBody": prev_body,
                    "chunks": sync_mod.split_chunks(prev_body),
                }
            },
            "ackedHandoffs": [],
        }
        meta = {}
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"):
            items, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n4", "title": "For AI", "body": done_body}]},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=5_000_000,
                out_meta=meta,
            )
        self.assertEqual(items, [])
        self.assertIn("n4", meta["baselineUpdates"])

    def test_uncompleted_backlog_queued_prioritizes_mac_todo_and_drains_batches(self):
        state = {"schemaVersion": 2, "notes": {}, "ackedHandoffs": []}
        meta = {}
        notes = [
            {
                "id": "both_pend",
                "title": "Detox",
                "body": "디톡스 유튜브 쇼츠 차단 기능도 추가로 구현해줘",
                "updatedAt": "2026-11-24T10:00:00Z",
            },
            {
                "id": "mac_only",
                "title": "for ai",
                "body": "for ai 맥 앱 사진 삽입 구현해줘\n[Auto FOR AI 상태] Windows 완료 (Mac 대기)",
                "updatedAt": "2026-11-24T09:00:00Z",
            },
            {
                "id": "mac_done",
                "title": "Pomodoro",
                "body": "이미 끝난 작업\n[Auto FOR AI 상태] Mac 완료 (Windows 대기)",
                "updatedAt": "2026-11-24T11:00:00Z",
            },
        ]
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"):
            items, snapshots = sync_mod.collect_candidates(
                {"notes": notes},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=1_800_000_000_000,
                max_batch=1,
                out_meta=meta,
            )
        # mac_only (Win✓ Mac 대기) must be prioritized first, mac_done skipped, max_batch=1 limits to 1 item
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["noteId"], "mac_only")
        self.assertEqual(items[0]["appId"], "for_ai")
        self.assertTrue(meta["hasMoreBacklog"])
        self.assertEqual(list(snapshots.keys()), ["mac_only"])

    def test_risesync_inferred_by_app_id(self):
        self.assertEqual(sync_mod.infer_app_id("risesync", "위치 권한 체크해줘"), "risesync")
        self.assertEqual(sync_mod.infer_app_id("라이즈싱크", "알람 버그"), "risesync")

    def test_onlychat_boot_called_only_when_items_present(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / "state.json"
            auto_state_path = Path(tmp) / "auto_for_ai_state.json"
            auto_cfg_path = Path(tmp) / "auto_for_ai_config.json"
            auto_state_path.write_text(json.dumps({"version": 1, "paused": False, "onlychatPaused": False, "updatedAtMs": 1}), encoding="utf-8")
            auto_cfg_path.write_text(json.dumps({"version": 1, "executionMode": "onlychat", "updatedAtMs": 1}), encoding="utf-8")
            args_base = argparse.Namespace(
                dry_run=False,
                once=True,
                onlychat_url=None,
                state_file=str(state_path),
                min_chars=15,
                idle_seconds=180,
                max_batch=5,
                boot_onlychat=True,
                baseline_only=False,
                force=True,
                skip_stage1=True,
            )

            # Case A: already Mac-done note -> 0 items -> ensure_onlychat_running must NOT be called
            with mock.patch.dict(os.environ, {"FOR_AI_AUTO_STATE_FILE": str(auto_state_path), "FOR_AI_AUTO_CONFIG_FILE": str(auto_cfg_path)}), \
                 mock.patch.object(sync_mod, "discover_bluecloud_token", return_value="tok"), \
                 mock.patch.object(sync_mod, "api_request", side_effect=[
                     {"username": "rogan", "revision": 5, "notes": [{"id": "n1", "title": "A", "body": "기존 완료\n[Auto FOR AI 상태] Mac 완료 (Windows 대기)"}]},
                     {"handoffs": []},
                 ]), \
                 mock.patch.object(sync_mod, "ensure_onlychat_running") as boot_mock:
                rc = sync_mod.run_sync(args_base)
            self.assertEqual(rc, 0)
            boot_mock.assert_not_called()

            # Case B: actionable edit with immediate trigger -> ensure_onlychat_running IS called
            with mock.patch.dict(os.environ, {"FOR_AI_AUTO_STATE_FILE": str(auto_state_path), "FOR_AI_AUTO_CONFIG_FILE": str(auto_cfg_path)}), \
                 mock.patch.object(sync_mod, "discover_bluecloud_token", return_value="tok"), \
                 mock.patch.object(sync_mod, "discover_onlychat_token", return_value="oc_tok"), \
                 mock.patch.object(sync_mod, "api_request", side_effect=[
                     {"username": "rogan", "revision": 6, "notes": [{"id": "n1", "title": "A", "body": "초기 노트 내용입니다.\n새 작업 ㄱㄱ"}]},
                     {"handoffs": []},
                 ]), \
                 mock.patch.object(sync_mod, "ensure_onlychat_running", return_value="http://127.0.0.1:8899") as boot_mock, \
                 mock.patch.object(sync_mod, "post_to_onlychat", return_value={"ok": True, "added": 1}):
                rc2 = sync_mod.run_sync(args_base)
            self.assertEqual(rc2, 0)
            boot_mock.assert_called_once_with(None, boot_if_down=True, wait_seconds=20)
            saved = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(saved["lastRevision"], 6)

    def test_post_to_onlychat_falls_back_on_404_to_legacy_feedback(self):
        import io
        import urllib.error

        class _FakeResp:
            def __init__(self, payload):
                self._payload = json.dumps(payload).encode("utf-8")

            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

            def read(self):
                return self._payload

        calls = []

        def fake_urlopen(req, timeout=15):
            if req.full_url.endswith("/api/v1/account-chain") or req.full_url.endswith("/api/status"):
                raise sync_mod.urllib.error.HTTPError(
                    req.full_url, 404, "Not Found", {}, io.BytesIO(b"not found")
                )
            calls.append(req.full_url)
            if req.full_url.endswith("/api/forai-feedback/ingest"):
                raise sync_mod.urllib.error.HTTPError(
                    req.full_url, 404, "Not Found", {}, io.BytesIO(b"not found")
                )
            return _FakeResp({"ok": True, "duplicate": False})

        with mock.patch.object(sync_mod.urllib.request, "urlopen", side_effect=fake_urlopen):
            res = sync_mod.post_to_onlychat(
                "http://127.0.0.1:8899",
                "tok",
                [{"id": "note-9-abc", "noteId": "note-9", "title": "FF", "appId": "focus_fence", "text": "고쳐줘"}],
            )
        self.assertEqual(res["added"], 1)
        self.assertEqual(res["fallback"], "legacy_feedback")
        self.assertEqual(len(calls), 2)

    def test_rust_core_dylib_loaded_and_available(self):
        self.assertTrue(sync_mod.rust_engine_available())

    def test_rust_terse_request_not_skipped(self):
        state = {"schemaVersion": 2, "notes": {}, "ackedHandoffs": []}
        meta = {}
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"):
            items, _ = sync_mod.collect_candidates(
                {
                    "notes": [
                        {
                            "id": "n_terse",
                            "title": "Detox",
                            "body": "버그 고쳐줘",
                            "updatedAt": "2026-11-24T09:00:00Z",
                        }
                    ]
                },
                {"handoffs": []},
                state,
                min_chars=15,
                idle_seconds=180,
                now_ms=1_800_000_000_000,
                out_meta=meta,
            )
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["appId"], "detox")

    def test_rust_section_based_win_done_mac_todo_prioritized(self):
        state = {"schemaVersion": 2, "notes": {}, "ackedHandoffs": []}
        notes = [
            {
                "id": "n_other",
                "title": "Pomodoro",
                "body": "포모도로 위젯 타이머 동기화 수정해줘",
                "updatedAt": "2026-11-24T11:00:00Z",
            },
            {
                "id": "n_sec_mac",
                "title": "RiseSync",
                "body": "알람 연동\n## Windows\n- [x] 완료\n## Mac\n- [ ] 백그라운드 위치 체크 추가해줘",
                "updatedAt": "2026-11-24T08:00:00Z",
            },
        ]
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"):
            items, _ = sync_mod.collect_candidates(
                {"notes": notes},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=1_800_000_000_000,
                max_batch=1,
            )
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["noteId"], "n_sec_mac")
        self.assertEqual(items[0]["appId"], "risesync")
        self.assertEqual(items[0]["dualOsStatus"], "mac_todo")

    def test_rust_new_line_after_mac_done_is_dispatched_not_skipped(self):
        prev_body = "기존 요구사항\n[Auto FOR AI 상태] Mac 완료 (Windows 대기)"
        new_body = prev_body + "\n추가: 맥 설정 화면에 알림 테스트 버튼도 넣어줘"
        state = {
            "schemaVersion": 2,
            "notes": {
                "n_post": {
                    "bodyHash": _sha(prev_body),
                    "dispatchedHash": _sha(prev_body),
                    "lastBody": prev_body,
                    "chunks": sync_mod.split_chunks(prev_body),
                }
            },
            "ackedHandoffs": [],
        }
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"):
            items, _ = sync_mod.collect_candidates(
                {
                    "notes": [
                        {
                            "id": "n_post",
                            "title": "Focus Fence",
                            "body": new_body,
                            "updatedAt": "2026-11-24T09:00:00Z",
                        }
                    ]
                },
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=1_800_000_000_000,
            )
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["appId"], "focus_fence")

    def test_rust_interrupted_inbox_status_recovers_same_hash_dispatch(self):
        body = "3F 브라우저는 FF와 자동 연동되게 해줘"
        body_hash = _sha(body)
        default_item_id = f"note-n_retry-{body_hash[:10]}"
        fb_key = sync_mod._ingest_inbox_key(default_item_id)
        state = {
            "schemaVersion": 2,
            "notes": {
                "n_retry": {
                    "bodyHash": body_hash,
                    "dispatchedHash": body_hash,
                    "lastBody": body,
                    "chunks": sync_mod.split_chunks(body),
                    "lastFeedbackKey": fb_key,
                    "retryCount": 0,
                }
            },
            "ackedHandoffs": [],
        }
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={fb_key: "interrupted"}):
            items, _ = sync_mod.collect_candidates(
                {
                    "notes": [
                        {
                            "id": "n_retry",
                            "title": "3F Browser",
                            "body": body,
                            "updatedAt": "2026-11-24T09:00:00Z",
                        }
                    ]
                },
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=1_800_000_000_000,
            )
        self.assertEqual(len(items), 1)
        self.assertTrue(items[0]["id"].endswith("-r1"))
        self.assertEqual(items[0]["appId"], "threef_browser")

    def test_rust_direct_eval_skips_checkbox_toggle_and_deletion(self):
        res = sync_mod.evaluate_note_work_rust(
            title="Pomodoro",
            prev_body="- [ ] 알림 수정\n옛날 메모 삭제할 것",
            new_body="- [x] 알림 수정",
            platform="darwin",
            already_dispatched_same_hash=False,
            last_inbox_status="",
            idle_elapsed_ms=200_000,
            idle_threshold_ms=180_000,
        )
        self.assertIsNotNone(res)
        self.assertEqual(res["decision"], "skip")

    def test_run_sync_does_not_short_circuit_when_revision_unchanged_and_note_interrupted(self):
        body = "세콤 텔레그램 필터 예외 수정해줘"
        body_hash = _sha(body)
        default_item_id = f"note-n_rev-{body_hash[:10]}"
        fb_key = sync_mod._ingest_inbox_key(default_item_id)
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / "state.json"
            state_path.write_text(json.dumps({
                "schemaVersion": 2,
                "lastRevision": 77,
                "notes": {
                    "n_rev": {
                        "bodyHash": body_hash,
                        "dispatchedHash": body_hash,
                        "lastBody": body,
                        "chunks": sync_mod.split_chunks(body),
                        "lastFeedbackKey": fb_key,
                        "retryCount": 0,
                    }
                },
                "ackedHandoffs": [],
            }), encoding="utf-8")
            args = argparse.Namespace(
                dry_run=False,
                once=True,
                onlychat_url="http://127.0.0.1:8899",
                state_file=str(state_path),
                min_chars=15,
                idle_seconds=0,
                max_batch=5,
                boot_onlychat=False,
                baseline_only=False,
                force=False,
                skip_stage1=True,
            )
            auto_state_path = Path(tmp) / "auto_for_ai_state.json"
            auto_cfg_path = Path(tmp) / "auto_for_ai_config.json"
            auto_state_path.write_text(json.dumps({"version": 1, "paused": False, "onlychatPaused": False, "updatedAtMs": 1}), encoding="utf-8")
            auto_cfg_path.write_text(json.dumps({"version": 1, "executionMode": "onlychat", "updatedAtMs": 1}), encoding="utf-8")
            with mock.patch.dict(os.environ, {"FOR_AI_AUTO_STATE_FILE": str(auto_state_path), "FOR_AI_AUTO_CONFIG_FILE": str(auto_cfg_path)}), \
                 mock.patch.object(sync_mod, "current_platform", return_value="darwin"), \
                 mock.patch.object(sync_mod, "discover_bluecloud_token", return_value="tok"), \
                 mock.patch.object(sync_mod, "discover_onlychat_token", return_value="oc_tok"), \
                 mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={fb_key: "interrupted"}), \
                 mock.patch.object(sync_mod, "api_request", side_effect=[
                     {"username": "rogan", "revision": 77, "notes": [{"id": "n_rev", "title": "secom", "body": body, "updatedAt": "2026-11-24T09:00:00Z"}]},
                     {"handoffs": []},
                 ]), \
                 mock.patch.object(sync_mod, "ensure_onlychat_running", return_value="http://127.0.0.1:8899"), \
                 mock.patch.object(sync_mod, "post_to_onlychat", return_value={"ok": True, "added": 1}) as post_mock:
                rc = sync_mod.run_sync(args)
            self.assertEqual(rc, 0)
            self.assertEqual(post_mock.call_count, 1)
            dispatched_items = post_mock.call_args[0][2]
            self.assertEqual(len(dispatched_items), 1)
            self.assertTrue(dispatched_items[0]["id"].endswith("-r1"))
            self.assertEqual(dispatched_items[0]["appId"], "secom")
            saved = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(saved["notes"]["n_rev"]["retryCount"], 1)

    def test_raw_unstructured_note_gets_structuring_directive_while_checklist_keeps_delta(self):
        state = {"schemaVersion": 2, "notes": {}, "ackedHandoffs": []}
        notes = [
            {
                "id": "n_raw",
                "title": "Detox",
                "body": "맥이랑 윈도우 다 유튜브 쇼츠 차단 고쳐줘",
                "updatedAt": "2026-11-24T09:00:00Z",
            },
            {
                "id": "n_chk",
                "title": "Pomodoro",
                "body": "## Mac\n- [x] 완료됨\n- [ ] 알림음 설정 수정해줘",
                "updatedAt": "2026-11-24T09:00:00Z",
            },
        ]
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"):
            items, _ = sync_mod.collect_candidates(
                {"notes": notes},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=1_800_000_000_000,
            )
        by_id = {it["noteId"]: it for it in items}
        self.assertIn("[원문 보존 · 1회 구조화 후 순차 실행]", by_id["n_raw"]["text"])
        self.assertNotIn("[원문 보존 · 1회 구조화 후 순차 실행]", by_id["n_chk"]["text"])

    def test_interrupted_note_with_footer_only_update_is_recovered(self):
        prev_body = "위치 권한 확인 알람 고쳐줘"
        new_body = prev_body + "\n─── 🤖 Auto FOR AI 처리 현황 ───\n상태: ⏸️ 대기\n─────────────────────────────"
        fb_key = sync_mod._ingest_inbox_key(f"note-n_ft-{_sha(prev_body)[:10]}")
        state = {
            "schemaVersion": 2,
            "notes": {
                "n_ft": {
                    "bodyHash": _sha(prev_body),
                    "dispatchedHash": _sha(prev_body),
                    "lastBody": prev_body,
                    "chunks": sync_mod.split_chunks(prev_body),
                    "lastFeedbackKey": fb_key,
                    "retryCount": 0,
                }
            },
            "ackedHandoffs": [],
        }
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={fb_key: "interrupted"}):
            items, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n_ft", "title": "RiseSync", "body": new_body, "updatedAt": "2026-11-24T09:00:00Z"}]},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=1_800_000_000_000,
            )
        self.assertEqual(len(items), 1)
        self.assertTrue(items[0]["id"].endswith("-r1"))
        self.assertEqual(items[0]["appId"], "risesync")

    def test_interrupted_pending_handoff_retried_even_when_acked(self):
        hid = "hof_retry_1"
        fb_key = sync_mod._ingest_inbox_key(f"hof-{hid}")
        state = {"schemaVersion": 2, "notes": {}, "ackedHandoffs": [hid], "handoffMeta": {}}
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={fb_key: "interrupted"}):
            items, _ = sync_mod.collect_candidates(
                {"notes": []},
                {"handoffs": [{"id": hid, "status": "pending", "targetPlatform": "mac", "project": "only_chat", "title": "Parity", "instructions": "맥 반영해줘"}]},
                state,
                now_ms=1_800_000_000_000,
            )
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["id"], f"hof-{hid}-r1")
        self.assertEqual(items[0]["appId"], "only_chat")

    def test_haejullae_actionable_and_aieb_for_ai_and_mac_opt_out(self):
        state = {"schemaVersion": 2, "notes": {}, "ackedHandoffs": []}
        notes = [
            {"id": "n_rise", "title": "risesync", "body": "위치 권한을 이미 허락한 경우에는 더이상 안뜨게 해줄래?", "updatedAt": "2026-11-24T09:00:00Z"},
            {"id": "n_aieb", "title": "AIEB", "body": "Ctrl+V 할 때 내가 글을 쓰는 for ai 영역에 사진 붙여넣기 가능하게 해줘", "updatedAt": "2026-11-24T09:00:00Z"},
            {"id": "n_opt", "title": "Secom", "body": "이건 아직 맥에 없어 작업 하지마 맥은", "updatedAt": "2026-11-24T09:00:00Z"},
        ]
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"):
            items, _ = sync_mod.collect_candidates(
                {"notes": notes},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=1_800_000_000_000,
            )
        by_id = {it["noteId"]: it for it in items}
        self.assertIn("n_rise", by_id)
        self.assertEqual(by_id["n_rise"]["appId"], "risesync")
        self.assertIn("n_aieb", by_id)
        self.assertEqual(by_id["n_aieb"]["appId"], "for_ai")
        self.assertNotIn("n_opt", by_id)

    def test_interrupted_recovery_skips_colliding_retry_suffixes_to_r2(self):
        body = "3F 브라우저는 FF와 자동 연동되게 해줘"
        body_hash = _sha(body)
        base_id = f"note-n_col-{body_hash[:10]}"
        k0 = sync_mod._ingest_inbox_key(base_id)
        k1 = sync_mod._ingest_inbox_key(f"{base_id}-r1")
        state = {
            "schemaVersion": 2,
            "notes": {
                "n_col": {
                    "bodyHash": body_hash,
                    "dispatchedHash": body_hash,
                    "lastBody": body,
                    "chunks": sync_mod.split_chunks(body),
                    "lastFeedbackKey": k0,
                    "retryCount": 0,
                }
            },
            "ackedHandoffs": [],
        }
        with mock.patch.object(sync_mod, "current_platform", return_value="darwin"), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={k0: "interrupted", k1: "interrupted"}):
            items, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n_col", "title": "3F Browser", "body": body, "updatedAt": "2026-11-24T09:00:00Z"}]},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=1_800_000_000_000,
            )
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["id"], f"{base_id}-r2")

    def test_pre_fix_blocked_entries_recover_while_post_fix_blocked_stay_blocked(self):
        body = "포모도로 창 크기 저장 버그 수정해줘"
        body_hash = _sha(body)
        base_id = f"note-n_cut-{body_hash[:10]}"
        k0 = sync_mod._ingest_inbox_key(base_id)

        state = {
            "schemaVersion": 2,
            "notes": {
                "n_cut": {
                    "bodyHash": body_hash,
                    "dispatchedHash": body_hash,
                    "lastBody": body,
                    "chunks": sync_mod.split_chunks(body),
                    "lastFeedbackKey": k0,
                    "retryCount": 2,
                }
            },
            "ackedHandoffs": [],
        }

        # Case 1: Blocked BEFORE cutoff -> recovered as -r1
        pre_entries = {k0: {"status": "blocked", "updatedAt": "2026-11-25T02:29:19Z"}}
        with mock.patch.object(sync_mod, "PRE_FIX_RECOVERY_CUTOFF_ISO", "2026-11-25T02:30:20Z"), \
             mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
             mock.patch.object(sync_mod, "_load_inbox_entries", return_value=pre_entries), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={k0: "blocked"}):
            items_pre, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n_cut", "title": "Pomodoro", "body": body, "updatedAt": "2026-11-24T09:00:00Z"}]},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=1_800_000_000_000,
            )
        self.assertEqual(len(items_pre), 1)
        self.assertEqual(items_pre[0]["id"], f"{base_id}-r1")

        # Case 2: Blocked AFTER cutoff and within cooldown -> NOT auto-retried yet
        post_entries = {k0: {"status": "blocked", "updatedAt": "2026-11-25T02:31:00Z"}}
        state["notes"]["n_cut"]["syncedAt"] = 1_800_000_000_000 - 60_000
        with mock.patch.object(sync_mod, "PRE_FIX_RECOVERY_CUTOFF_ISO", "2026-11-25T02:30:20Z"), \
             mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
             mock.patch.object(sync_mod, "_load_inbox_entries", return_value=post_entries), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={k0: "blocked"}):
            items_post, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n_cut", "title": "Pomodoro", "body": body, "updatedAt": "2026-11-24T09:00:00Z"}]},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=1_800_000_000_000,
            )
        self.assertEqual(items_post, [])

    def test_post_fix_blocked_recovers_after_cooldown_and_caps_at_max_retries(self):
        body = "포모도로 일시적 차단 자동 복구 테스트"
        body_hash = _sha(body)
        base_id = f"note-n_cd-{body_hash[:10]}"
        k0 = sync_mod._ingest_inbox_key(base_id)
        entries = {k0: {"status": "failed", "updatedAt": "2026-11-25T09:00:00Z"}}
        base_ms = sync_mod._parse_iso_ms("2026-11-25T09:00:00Z")

        def run_at(elapsed_ms: int, retry_count: int):
            state = {
                "schemaVersion": 2,
                "notes": {
                    "n_cd": {
                        "bodyHash": body_hash,
                        "dispatchedHash": body_hash,
                        "lastBody": body,
                        "chunks": sync_mod.split_chunks(body),
                        "lastFeedbackKey": k0,
                        "retryCount": retry_count,
                        "transientRetryCount": retry_count,
                        "syncedAt": base_ms,
                    }
                },
                "ackedHandoffs": [],
            }
            with mock.patch.object(sync_mod, "PRE_FIX_RECOVERY_CUTOFF_ISO", "2026-11-25T08:13:00Z"), \
                 mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
                 mock.patch.object(sync_mod, "_load_inbox_entries", return_value=entries), \
                 mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={k0: "failed"}):
                return sync_mod.collect_candidates(
                    {"notes": [{"id": "n_cd", "title": "Pomodoro", "body": body, "updatedAt": "2026-11-24T09:00:00Z"}]},
                    {"handoffs": []},
                    state,
                    idle_seconds=180,
                    now_ms=base_ms + elapsed_ms,
                )[0]

        # Within 20 min cooldown (10 min): still skipped
        self.assertEqual(run_at(10 * 60 * 1000, 0), [])
        # Past 20 min cooldown (21 min) with retryCount=0 -> auto-recovers as -r1
        rec0 = run_at(21 * 60 * 1000, 0)
        self.assertEqual(len(rec0), 1)
        self.assertEqual(rec0[0]["id"], f"{base_id}-r1")
        # Past 20 min cooldown with retryCount=2 (< 3) -> auto-recovers as -r3
        rec2 = run_at(21 * 60 * 1000, 2)
        self.assertEqual(len(rec2), 1)
        self.assertEqual(rec2[0]["id"], f"{base_id}-r3")
        # At max transient retries (retryCount=3): stops retrying even after 50 min
        self.assertEqual(run_at(50 * 60 * 1000, 3), [])

    def test_sync_completed_handoffs_upstream_patches_bluecloud(self):
        hid = "hof_done_1"
        fb_key = sync_mod._ingest_inbox_key(f"hof-{hid}")
        handoffs_resp = {
            "handoffs": [
                {"id": hid, "status": "pending", "targetPlatform": "mac", "title": "Done Parity"},
                {"id": "hof_win", "status": "pending", "targetPlatform": "windows", "title": "Win Parity"},
            ]
        }
        state = {"handoffMeta": {}}
        with mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
             mock.patch.object(sync_mod, "api_request", return_value={"ok": True}) as api_mock:
            synced = sync_mod._sync_completed_handoffs_upstream(
                handoffs_resp, state, "blue_tok", {fb_key: "completed"}
            )
        self.assertEqual(synced, 1)
        api_mock.assert_called_once()
        self.assertEqual(api_mock.call_args[0][0], "PATCH")
        self.assertIn(hid, api_mock.call_args[0][1])
        self.assertEqual(handoffs_resp["handoffs"][0]["status"], "completed")

    def test_baselined_note_never_ingested_into_inbox_is_dispatched_while_non_actionable_records_skipped_hash(self):
        act_body = "FF x detox에서 취침 전에 유튜브 허용 키워드 차단 기능 고쳐줘"
        act_hash = _sha(act_body)
        non_body = "3"
        non_hash = _sha(non_body)
        now_ms = 1_800_000_000_000
        old_sync_ms = now_ms - (10 * 60 * 1000)
        state = {
            "schemaVersion": 2,
            "notes": {
                "n_act": {
                    "bodyHash": act_hash,
                    "dispatchedHash": act_hash,
                    "lastBody": act_body,
                    "chunks": sync_mod.split_chunks(act_body),
                    "syncedAt": old_sync_ms,
                },
                "n_non": {
                    "bodyHash": non_hash,
                    "dispatchedHash": non_hash,
                    "lastBody": non_body,
                    "chunks": sync_mod.split_chunks(non_body),
                    "syncedAt": old_sync_ms,
                },
            },
            "ackedHandoffs": [],
        }
        notes_resp = {
            "notes": [
                {"id": "n_act", "title": "FF x detox", "body": act_body, "updatedAt": "2026-11-26T00:00:00Z"},
                {"id": "n_non", "title": "For ai", "body": non_body, "updatedAt": "2026-11-26T00:00:00Z"},
            ]
        }
        meta = {}
        with mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
             mock.patch.object(sync_mod, "_load_inbox_entries", return_value={}), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={}):
            items, _ = sync_mod.collect_candidates(
                notes_resp,
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=now_ms,
                out_meta=meta,
            )
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["noteId"], "n_act")
        self.assertEqual(meta["baselineUpdates"]["n_non"]["skippedHash"], non_hash)

    def test_discover_onlychat_token_falls_back_to_memosquare_connector_json(self):
        import os
        import tempfile
        from pathlib import Path

        with tempfile.TemporaryDirectory() as tmp:
            fake_home = Path(tmp)
            codex_conn = fake_home / ".my-codex/for-ai-connector.json"
            codex_conn.parent.mkdir(parents=True, exist_ok=True)
            codex_conn.write_text("{corrupt", encoding="utf-8")

            app_conn = fake_home / "Library/Containers/com.rogan.memosquare/Data/Library/Application Support/com.rogan.memosquare/Connector/connection.json"
            app_conn.parent.mkdir(parents=True, exist_ok=True)
            app_conn.write_text(json.dumps({"enabled": True, "token": "fallback-tok-123"}), encoding="utf-8")

            env_clean = {k: v for k, v in os.environ.items() if k != "ONLY_CHAT_FORAI_TOKEN"}
            with mock.patch.dict(os.environ, env_clean, clear=True), \
                 mock.patch.object(Path, "home", return_value=fake_home):
                self.assertEqual(sync_mod.discover_onlychat_token(), "fallback-tok-123")

    def test_discover_onlychat_endpoint_probes_8899_and_no_duplicate_boot_when_running(self):
        import os
        import tempfile
        from pathlib import Path

        class _OkResp:
            status = 200

            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

        with tempfile.TemporaryDirectory() as tmp:
            fake_home = Path(tmp)
            env_clean = {k: v for k, v in os.environ.items() if k != "FOR_AI_ONLY_CHAT_API"}
            with mock.patch.dict(os.environ, env_clean, clear=True), \
                 mock.patch.object(Path, "home", return_value=fake_home), \
                 mock.patch.object(sync_mod.urllib.request, "urlopen", return_value=_OkResp()):
                self.assertEqual(sync_mod.discover_onlychat_endpoint(None), "http://127.0.0.1:8899")

        with mock.patch.object(sync_mod.sys, "platform", "darwin"), \
             mock.patch.object(sync_mod, "discover_onlychat_endpoint", return_value=None), \
             mock.patch.object(sync_mod, "_is_mac_onlychat_process_running", return_value=True), \
             mock.patch.object(sync_mod.subprocess, "Popen") as popen_mock, \
             mock.patch.object(sync_mod.time, "sleep", side_effect=lambda _: None):
            sync_mod.ensure_onlychat_running(None, boot_if_down=True, wait_seconds=1)
        popen_mock.assert_not_called()

    def test_extract_local_os_stage1_body_filters_peer_os_and_raw_block(self):
        stage1_body = (
            "<!-- for_ai_stage1_structured:v1 raw_hash=deadbeef01 -->\n"
            "<!-- for_ai_os_status: win=false, mac=false -->\n"
            "# 📋 크로스 OS 기능 정리\n\n"
            "- **대상 앱**: `threef_browser`\n\n"
            "## 🖥️ Windows 할 일 [Windows]\n"
            "- [ ] Windows WebView2 전체화면 API 활성화\n\n"
            "## 🍎 Mac 할 일 [Mac]\n"
            "- [ ] Mac WKWebView 전체화면 델리게이트 수정\n\n"
            "## 📱 iOS 할 일 [iOS]\n"
            "- [ ] iOS 인라인 플레이어 유지\n\n"
            "---\n"
            "## 📝 원문 (보존)\n"
            "```text\n"
            "원래 평상어 원문\n"
            "- [ ] 옛날 원문 미체크 항목\n"
            "```\n"
            "<!-- for_ai_stage1_end -->"
        )
        mac_filtered = sync_mod._extract_local_os_stage1_body(stage1_body, is_mac=True)
        self.assertIn("Mac WKWebView 전체화면 델리게이트 수정", mac_filtered)
        self.assertIn("iOS 인라인 플레이어 유지", mac_filtered)
        self.assertNotIn("Windows WebView2", mac_filtered)
        self.assertNotIn("옛날 원문 미체크 항목", mac_filtered)

        win_filtered = sync_mod._extract_local_os_stage1_body(stage1_body, is_mac=False)
        self.assertIn("Windows WebView2 전체화면 API 활성화", win_filtered)
        self.assertNotIn("Mac WKWebView", win_filtered)
        self.assertNotIn("iOS 인라인 플레이어 유지", win_filtered)
        self.assertNotIn("옛날 원문 미체크 항목", win_filtered)

        stage1_with_done = stage1_body.replace(
            "- [ ] Mac WKWebView 전체화면 델리게이트 수정",
            "- [x] 이미 완료된 Mac 작업\n- [ ] Mac WKWebView 전체화면 델리게이트 수정",
        )
        mac_only_todo = sync_mod._extract_local_os_stage1_body(stage1_with_done, is_mac=True)
        self.assertNotIn("이미 완료된 Mac 작업", mac_only_todo)
        self.assertIn("Mac WKWebView 전체화면 델리게이트 수정", mac_only_todo)

        many_todos = (
            "<!-- for_ai_stage1_structured:v1 raw_hash=deadbeef99 -->\n"
            "# 📋 기능 5개\n"
            "## 🍎 Mac 할 일 [Mac]\n"
            "- [ ] 할일 1\n- [ ] 할일 2\n- [ ] 할일 3\n- [ ] 할일 4\n- [ ] 할일 5\n"
        )
        batched = sync_mod._extract_local_os_stage1_body(many_todos, is_mac=True, max_tasks=3)
        self.assertIn("할일 1", batched)
        self.assertIn("할일 3", batched)
        self.assertNotIn("할일 4", batched)
        self.assertIn("우선 3건만 전달", batched)
        full_bug = sync_mod._extract_local_os_stage1_body(many_todos, is_mac=True, max_tasks=None)
        self.assertIn("할일 5", full_bug)

    def test_collect_candidates_keeps_mac_and_ios_without_duplicating_steps_for_platform_mac(self):
        stage1_body = (
            "<!-- for_ai_stage1_structured:v1 raw_hash=deadbeef02 -->\n"
            "<!-- for_ai_os_status: win=false, mac=false -->\n"
            "# 📋 3F 브라우저 & iOS 연동\n\n"
            "## 🖥️ Windows 할 일 [Windows]\n"
            "- [ ] Windows WebView2 전체화면 API 수정\n\n"
            "## 🍎 Mac 할 일 [Mac]\n"
            "- [ ] macOS WKWebView 전체화면 활성화\n\n"
            "## 📱 iOS 할 일 [iOS]\n"
            "- [ ] iOS 인라인 사진 삽입 동작 점검\n\n"
            "---\n"
            "## 📝 원문 (보존)\n"
            "```text\n"
            "전체화면 고쳐줘\n"
            "```\n"
            "<!-- for_ai_stage1_end -->"
        )
        state = {"schemaVersion": 2, "notes": {}, "ackedHandoffs": []}
        with mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
             mock.patch.object(sync_mod, "_load_inbox_entries", return_value={}), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={}):
            items, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n_mac_ios", "title": "3F", "body": stage1_body, "updatedAt": "2026-11-25T01:00:00Z"}]},
                {"handoffs": []},
                state,
                idle_seconds=0,
                include_initial=True,
                now_ms=1_800_000_000_000,
            )
        self.assertEqual(len(items), 1)
        payload_text = items[0]["text"]
        self.assertIn("macOS WKWebView 전체화면 활성화", payload_text)
        self.assertIn("iOS 인라인 사진 삽입 동작 점검", payload_text)
        self.assertNotIn("Windows WebView2", payload_text)
        self.assertEqual(payload_text.count("macOS WKWebView 전체화면 활성화"), 1)
        self.assertEqual(payload_text.count("iOS 인라인 사진 삽입 동작 점검"), 1)

    def test_cooldown_retry_uses_unique_suffix_without_exhausting_transient_limit(self):
        body = "포모도로 일시적 실패 접미사 분리 테스트"
        body_hash = _sha(body)
        base_id = f"note-n_sep-{body_hash[:10]}"
        k0 = sync_mod._ingest_inbox_key(base_id)
        k1 = sync_mod._ingest_inbox_key(f"{base_id}-r1")
        k2 = sync_mod._ingest_inbox_key(f"{base_id}-r2")
        base_ms = sync_mod._parse_iso_ms("2026-11-25T10:00:00Z")
        entries = {
            k0: {"status": "failed", "updatedAt": "2026-11-25T10:00:00Z"},
            k1: {"status": "blocked", "updatedAt": "2026-11-25T09:00:00Z"},
            k2: {"status": "failed", "updatedAt": "2026-11-25T09:05:00Z"},
        }
        statuses = {k: v["status"] for k, v in entries.items()}
        state = {
            "schemaVersion": 2,
            "notes": {
                "n_sep": {
                    "bodyHash": body_hash,
                    "dispatchedHash": body_hash,
                    "lastBody": body,
                    "chunks": sync_mod.split_chunks(body),
                    "lastFeedbackKey": k0,
                    "retryCount": 0,
                    "transientRetryCount": 0,
                    "syncedAt": base_ms,
                }
            },
            "ackedHandoffs": [],
        }
        meta = {}
        with mock.patch.object(sync_mod, "PRE_FIX_RECOVERY_CUTOFF_ISO", "2026-11-25T09:51:00Z"), \
             mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
             mock.patch.object(sync_mod, "_load_inbox_entries", return_value=entries), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value=statuses):
            items, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n_sep", "title": "Pomodoro", "body": body, "updatedAt": "2026-11-24T09:00:00Z"}]},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=base_ms + 21 * 60 * 1000,
                out_meta=meta,
            )
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["id"], f"{base_id}-r3")
        self.assertEqual(meta["transientRetryCounts"]["n_sep"], 1)

    def test_pre_mac_fix_completed_stage1_note_recovers_while_post_fix_stays_completed(self):
        stage1_body = (
            "<!-- for_ai_stage1_structured:v1 raw_hash=deadbeef09 -->\n"
            "<!-- for_ai_os_status: win=false, mac=false -->\n"
            "# 📋 RiseSync & iOS 알림 복구\n\n"
            "## 🍎 Mac 할 일 [Mac]\n"
            "- [ ] Mac RiseSync 상태 발행 수정\n\n"
            "## 📱 iOS 할 일 [iOS]\n"
            "- [ ] iOS 위젯 업데이트 점검\n"
        )
        body_hash = _sha(stage1_body)
        base_id = f"note-n_macdone-{body_hash[:10]}"
        k0 = sync_mod._ingest_inbox_key(base_id)

        def run_with_completed_at(completed_iso: str):
            entries = {k0: {"status": "completed", "updatedAt": completed_iso}}
            state = {
                "schemaVersion": 2,
                "notes": {
                    "n_macdone": {
                        "bodyHash": body_hash,
                        "dispatchedHash": body_hash,
                        "lastBody": stage1_body,
                        "chunks": sync_mod.split_chunks(stage1_body),
                        "lastFeedbackKey": k0,
                        "retryCount": 1,
                        "syncedAt": sync_mod._parse_iso_ms(completed_iso),
                    }
                },
                "ackedHandoffs": [],
            }
            with mock.patch.object(sync_mod, "MAC_OS_FILTER_FIX_CUTOFF_ISO", "2026-11-25T09:18:00Z"), \
                 mock.patch.object(sync_mod, "PRE_FIX_RECOVERY_CUTOFF_ISO", "2026-11-25T09:16:00Z"), \
                 mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
                 mock.patch.object(sync_mod, "_load_inbox_entries", return_value=entries), \
                 mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={k0: "completed"}):
                return sync_mod.collect_candidates(
                    {"notes": [{"id": "n_macdone", "title": "risesync", "body": stage1_body, "updatedAt": "2026-11-25T01:00:00Z"}]},
                    {"handoffs": []},
                    state,
                    idle_seconds=180,
                    now_ms=1_800_000_000_000,
                )[0]

        pre_items = run_with_completed_at("2026-11-25T09:17:00Z")
        self.assertEqual(len(pre_items), 1)
        self.assertIn("Mac RiseSync 상태 발행 수정", pre_items[0]["text"])
        self.assertEqual(run_with_completed_at("2026-11-25T09:20:00Z"), [])

    def test_deterministic_policy_block_skips_cooldown_retry(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            inbox_path = Path(tmpdir) / "for-ai-feedback-inbox.json"
            inbox_path.write_text(
                json.dumps(
                    {
                        "entries": {
                            "k_policy": {
                                "status": "blocked",
                                "updatedAt": "2026-11-25T10:15:00Z",
                                "failureReason": "작업 허용 목록 밖의 제공자 도구 이벤트가 감지되어 완료를 차단했습니다.",
                            },
                            "k_transient": {
                                "status": "blocked",
                                "updatedAt": "2026-11-25T10:15:00Z",
                                "failureReason": "All eligible provider tiers failed",
                            },
                        }
                    },
                    ensure_ascii=False,
                ),
                encoding="utf-8",
            )
            with mock.patch.object(sync_mod, "_INBOX_FILE_PATH", inbox_path):
                entries = sync_mod._load_inbox_entries()

        statuses = {"k_policy": "blocked", "k_transient": "blocked"}
        now_ms = sync_mod._parse_iso_ms("2026-11-25T10:45:00Z")
        sync_ms = sync_mod._parse_iso_ms("2026-11-25T10:16:00Z")

        self.assertEqual(
            sync_mod._effective_inbox_status(
                "k_policy",
                statuses,
                entries,
                now_ms=now_ms,
                transient_retry_count=0,
                synced_at_ms=sync_ms,
            ),
            ("blocked", False),
        )
        self.assertEqual(
            sync_mod._effective_inbox_status(
                "k_transient",
                statuses,
                entries,
                now_ms=now_ms,
                transient_retry_count=0,
                synced_at_ms=sync_ms,
            ),
            ("interrupted", False),
        )

    def test_windows_footer_and_spliced_end_tags_produce_no_candidate(self):
        base_core = (
            "<!-- for_ai_stage1_structured:v1 raw_hash=9a261a998d -->\n"
            "<!-- for_ai_os_status: win=false, mac=false -->\n"
            "# 📋 Focus Fence 앱 연동 고도화\n\n"
            "## 🍎 Mac 할 일 [Mac]\n"
            "- [ ] Mac 브라우저 확장 차단 상태 동기화 수정\n\n"
            "---\n"
            "## 📝 원문 (보존)\n"
            "```text\n"
            "브라우저 차단 상태 맞춰줘\n"
            "```\n"
            "<!-- for_ai_stage1_end -->"
        )
        prev_body = (
            base_core
            + "\n\n─── 🤖 Auto FOR AI 처리 현황 ───\n"
            + "상태: 🔄 진행중 | 프로젝트: focus_fence\n"
            + "모델/실행: gemini-4-hydrogen-low (run:d920f11d) | 갱신: 2026-11-25 21:03 (Windows)\n"
            + "비고: Read-Only 분석 완료 (run:d920f11d)\n"
            + "─────────────────────────────"
        )
        new_body = (
            "<!-- for_ai_stage1_structured:v1 raw_hash=9a261a998d -->\n"
            + base_core
            + "<!-- for_ai_stage1_end --><!-- for_ai_stage1_end -->\n"
            + "────────────<!-- for_ai_stage1_end --><!-- for_ai_stage1_end -->────────────\n"
            + "상태: 🔄 진행중 | 프로젝트: focus_fence\n"
            + "모델/실행: gemini-4-hydrogen-low (run:c4f2ce19) | 갱신: 2026-11-25 21:55 (Windows)\n"
            + "비고: OnlyChat 자동 실행 중 · 추가 확인 필요 (run:c4f2ce19)\n"
            + "────────────<!-- for_ai_stage1_end -->────────────"
        )
        self.assertEqual(
            sync_mod._normalize_lines_for_diff(prev_body),
            sync_mod._normalize_lines_for_diff(new_body),
        )
        self.assertNotIn("c4f2ce19", sync_mod._strip_transient_for_diff(new_body))
        self.assertNotIn("for_ai_stage1_end", sync_mod._strip_transient_for_diff(new_body))

        prev_hash = _sha(prev_body)
        state = {
            "schemaVersion": 2,
            "notes": {
                "n_ff": {
                    "bodyHash": prev_hash,
                    "dispatchedHash": prev_hash,
                    "lastBody": prev_body,
                    "chunks": sync_mod.split_chunks(sync_mod._strip_transient_for_diff(prev_body, preserve_os_status=True)),
                    "lastFeedbackKey": "fb_keep",
                    "syncedAt": 1_800_000_000_000,
                }
            },
            "ackedHandoffs": [],
        }
        meta: dict = {}
        with mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
             mock.patch.object(sync_mod, "_load_inbox_entries", return_value={"fb_keep": {"status": "running", "updatedAt": "2026-11-25T13:00:00Z"}}), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={"fb_keep": "running"}):
            items, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n_ff", "title": "FF", "body": new_body, "updatedAt": "2026-11-25T13:02:00Z"}]},
                {"handoffs": []},
                state,
                idle_seconds=0,
                include_initial=False,
                now_ms=1_800_000_120_000,
                out_meta=meta,
            )
        self.assertEqual(items, [])
        baseline_chunks = meta["baselineUpdates"]["n_ff"]["chunks"]
        self.assertFalse(any("c4f2ce19" in str(c) or "for_ai_stage1_end" in str(c) for c in baseline_chunks))

    def test_skips_loopback_auto_for_ai_sync_status_handoffs(self):
        handoffs_resp = {
            "handoffs": [
                {
                    "id": "hof_sync_noise",
                    "title": "[Auto FOR AI 동기화] detox",
                    "project": "focus_fence",
                    "targetPlatform": "mac",
                    "sourcePlatform": "mac",
                    "status": "pending",
                    "instructions": "상태 동기화 알림 수정 필요",
                }
            ]
        }
        state = {"schemaVersion": 2, "notes": {}, "ackedHandoffs": []}
        with mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
             mock.patch.object(sync_mod, "_load_inbox_entries", return_value={}), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={}):
            self.assertFalse(sync_mod._has_unacked_target_handoffs(handoffs_resp, state))
            items, _ = sync_mod.collect_candidates(
                {"notes": []},
                handoffs_resp,
                state,
                idle_seconds=0,
                include_initial=True,
                now_ms=1_800_000_000_000,
            )
        self.assertEqual(items, [])

    def test_accepts_cross_os_auto_for_ai_sync_handoffs(self):
        handoffs_resp = {
            "handoffs": [
                {
                    "id": "hof_sync_real",
                    "title": "[Auto FOR AI 동기화] detox",
                    "project": "focus_fence",
                    "targetPlatform": "mac",
                    "sourcePlatform": "windows",
                    "status": "pending",
                    "instructions": "Windows 실행 완료. mac 환경에 반영·검증해 주세요.",
                }
            ]
        }
        state = {"schemaVersion": 2, "notes": {}, "ackedHandoffs": []}
        with mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
             mock.patch.object(sync_mod, "_load_inbox_entries", return_value={}), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={}):
            self.assertTrue(sync_mod._has_unacked_target_handoffs(handoffs_resp, state))
            items, _ = sync_mod.collect_candidates(
                {"notes": []},
                handoffs_resp,
                state,
                idle_seconds=0,
                include_initial=True,
                now_ms=1_800_000_000_000,
            )
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["id"], "hof-hof_sync_real")
        self.assertEqual(items[0]["targetOs"], "mac")
        self.assertEqual(items[0]["sourceOs"], "windows")

    def test_large_note_caps_http_ingest_last_body_while_state_preserves_full_body(self):
        filler_lines = [f"- [x] 완료된 기존 항목 #{i} {'가'*80}" for i in range(420)]
        large_body = "# 📋 대용량 노트\n" + "\n".join(filler_lines) + "\n- [ ] Mac 신규 대용량 검증 항목 추가해줘"
        self.assertGreater(len(large_body), 40000)

        state = {"schemaVersion": 2, "notes": {}, "ackedHandoffs": []}
        with mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
             mock.patch.object(sync_mod, "_load_inbox_entries", return_value={}), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={}):
            items, snapshots = sync_mod.collect_candidates(
                {"notes": [{"id": "n_big", "title": "detox", "body": large_body, "updatedAt": "2026-11-25T16:00:00Z"}]},
                {"handoffs": []},
                state,
                idle_seconds=0,
                include_initial=True,
                now_ms=1_800_000_000_000,
            )
        self.assertEqual(len(items), 1)
        self.assertLessEqual(len(items[0]["lastBody"]), 16384)

        footer_only_update = (
            large_body
            + "\n\n─── 🤖 Auto FOR AI 처리 현황 ───\n"
            + "상태: 🔄 진행중 | 프로젝트: detox\n"
            + "갱신: 2026-11-26 01:30 (Windows)\n"
            + "─────────────────────────────"
        )
        big_hash = _sha(large_body)
        state_full = {
            "schemaVersion": 2,
            "notes": {
                "n_big": {
                    "bodyHash": big_hash,
                    "dispatchedHash": big_hash,
                    "lastBody": large_body,
                    "chunks": snapshots["n_big"],
                    "lastFeedbackKey": "fb_big",
                    "syncedAt": 1_800_000_000_000,
                }
            },
            "ackedHandoffs": [],
        }
        meta: dict = {}
        with mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
             mock.patch.object(sync_mod, "_load_inbox_entries", return_value={"fb_big": {"status": "running", "updatedAt": "2026-11-25T16:05:00Z"}}), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={"fb_big": "running"}):
            items_after, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n_big", "title": "detox", "body": footer_only_update, "updatedAt": "2026-11-25T16:10:00Z"}]},
                {"handoffs": []},
                state_full,
                idle_seconds=0,
                include_initial=False,
                now_ms=1_800_000_120_000,
                out_meta=meta,
            )
        self.assertEqual(items_after, [])
        self.assertGreater(len(meta["baselineUpdates"]["n_big"]["lastBody"]), 40000)

    def test_provider_outage_recovers_after_5min_without_incrementing_transient_retry(self):
        body = "디톡스 유튜브 쇼츠 차단 오류 고쳐줘"
        body_hash = _sha(body)
        base_id = f"note-n_outage-{body_hash[:10]}"
        k0 = sync_mod._ingest_inbox_key(base_id)
        base_ms = sync_mod._parse_iso_ms("2026-11-26T12:00:00Z")
        entries = {
            k0: {
                "status": "failed",
                "updatedAt": "2026-11-26T12:00:00Z",
                "failureReason": 'All eligible provider tiers failed. Provider attempts: [{"category":"provider_failure","provider":"account-router","model":"auto","rank":1}]',
            }
        }
        state = {
            "schemaVersion": 2,
            "notes": {
                "n_outage": {
                    "bodyHash": body_hash,
                    "dispatchedHash": body_hash,
                    "lastBody": body,
                    "chunks": sync_mod.split_chunks(body),
                    "lastFeedbackKey": k0,
                    "retryCount": 3,
                    "transientRetryCount": 3,
                    "syncedAt": base_ms,
                }
            },
            "ackedHandoffs": [],
        }
        meta = {}
        with mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
             mock.patch.object(sync_mod, "_load_inbox_entries", return_value=entries), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={k0: "failed"}):
            items, _ = sync_mod.collect_candidates(
                {"notes": [{"id": "n_outage", "title": "detox", "body": body, "updatedAt": "2026-11-26T11:00:00Z"}]},
                {"handoffs": []},
                state,
                idle_seconds=180,
                now_ms=base_ms + 310_000,
                out_meta=meta,
            )
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["id"], f"{base_id}-r4")
        self.assertEqual(meta["transientRetryCounts"]["n_outage"], 3)

    def test_post_to_onlychat_strips_last_body_and_splits_oversized_batches_under_180kb(self):
        class _FakeResp:
            def __init__(self, payload):
                self._payload = json.dumps(payload).encode("utf-8")

            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

            def read(self):
                return self._payload

        sent_payloads = []

        def fake_urlopen(req, timeout=15):
            raw = req.data
            self.assertLessEqual(len(raw), 180 * 1024)
            decoded = json.loads(raw.decode("utf-8"))
            for it in decoded["items"]:
                self.assertNotIn("lastBody", it)
            sent_payloads.append(decoded)
            return _FakeResp({"ok": True, "added": len(decoded["items"]), "coalesced": 0, "skipped": 0, "pendingCount": 0})

        big_text = "가" * 28000
        items = [
            {
                "id": f"note-split-{idx}",
                "noteId": f"n-{idx}",
                "title": f"Note {idx}",
                "appId": "detox",
                "text": big_text,
                "lastBody": "나" * 16000,
            }
            for idx in range(4)
        ]

        with mock.patch.object(sync_mod.urllib.request, "urlopen", side_effect=fake_urlopen):
            res = sync_mod.post_to_onlychat("http://127.0.0.1:8899", "tok", items)

        self.assertTrue(res["ok"])
        self.assertEqual(res["added"], 4)
        self.assertGreaterEqual(len(sent_payloads), 2)

    def test_is_verified_implementation_completed_rejects_analysis_only(self):
        self.assertFalse(
            sync_mod._is_verified_implementation_completed(
                {
                    "status": "completed",
                    "outcomeCode": "result_available_in_only_chat_session",
                    "analysisOnly": False,
                    "implementationCompleted": False,
                    "hasImplementationEvidence": False,
                }
            )
        )
        self.assertFalse(
            sync_mod._is_verified_implementation_completed(
                {
                    "status": "completed",
                    "outcomeCode": "completed",
                    "analysisOnly": True,
                    "implementationCompleted": False,
                    "hasImplementationEvidence": False,
                }
            )
        )
        self.assertTrue(
            sync_mod._is_verified_implementation_completed(
                {
                    "status": "completed",
                    "outcomeCode": "result_available_in_only_chat_session",
                    "analysisOnly": False,
                    "implementationCompleted": True,
                    "hasImplementationEvidence": True,
                }
            )
        )

    def test_provider_outage_retry_suppressed_when_onlychat_provider_unready(self):
        base_ms = 1_800_000_000_000
        key = "k_outage_gate"
        entries = {
            key: {
                "status": "blocked",
                "updatedAt": "2026-11-28T07:00:00Z",
                "failureReason": "작업 카드에 사용할 수 있는 검증된 AI Account Router 계정, 설치 확인된 Ollama 모델 또는 경로 소유권이 확인된 Antigravity 실행자가 없습니다.",
            }
        }
        st_blocked, _ = sync_mod._effective_inbox_status(
            key,
            {key: "blocked"},
            entries,
            now_ms=base_ms + 600_000,
            synced_at_ms=base_ms,
            provider_ready=False,
        )
        self.assertEqual(st_blocked, "blocked")

        st_recover, _ = sync_mod._effective_inbox_status(
            key,
            {key: "blocked"},
            entries,
            now_ms=base_ms + 600_000,
            synced_at_ms=base_ms,
            provider_ready=True,
        )
        self.assertEqual(st_recover, "interrupted")

    def test_analysis_only_completed_stage1_mac_note_recovers_after_cooldown(self):
        base_ms = 1_800_000_000_000
        key = "k_analysis_only"
        analysis_entry = {
            key: {
                "status": "completed",
                "updatedAt": "2026-11-26T00:00:00Z",
                "outcomeCode": "result_available_in_only_chat_session",
                "analysisOnly": True,
                "implementationCompleted": False,
                "hasImplementationEvidence": False,
            }
        }
        st_rec, _ = sync_mod._effective_inbox_status(
            key,
            {key: "completed"},
            analysis_entry,
            now_ms=base_ms + 2_000_000,
            synced_at_ms=base_ms,
            is_stage1_mac_todo=True,
            provider_ready=True,
        )
        self.assertEqual(st_rec, "interrupted")

        verified_entry = {
            key: {
                "status": "completed",
                "updatedAt": "2026-11-26T00:00:00Z",
                "outcomeCode": "result_available_in_only_chat_session",
                "analysisOnly": False,
                "implementationCompleted": True,
                "hasImplementationEvidence": True,
            }
        }
        st_done, _ = sync_mod._effective_inbox_status(
            key,
            {key: "completed"},
            verified_entry,
            now_ms=base_ms + 2_000_000,
            synced_at_ms=base_ms,
            is_stage1_mac_todo=True,
            provider_ready=True,
        )
        self.assertEqual(st_done, "completed")

    def test_extract_local_os_stage1_body_preserves_images_under_unchecked_tasks_only(self):
        body = """<!-- for_ai_stage1_structured:v1 raw_hash=abc1234567 -->
# 📋 이미지 맥락 유지 테스트
- **대상 앱**: `for_ai`
## 🖥️ Windows 할 일 [Windows]
- [ ] 윈도우 작업
![사진](win_only.png)
## 🍎 Mac 할 일 [Mac]
- [x] 이미 완료된 맥 작업
![사진](done_mac.png)
- [ ] 해결해야 할 맥 버그
![사진](bug_mac.png)
<!-- for_ai_stage1_end -->"""
        out = sync_mod._extract_local_os_stage1_body(body, is_mac=True, max_tasks=3)
        self.assertIn("해결해야 할 맥 버그", out)
        self.assertIn("![사진](bug_mac.png)", out)
        self.assertNotIn("done_mac.png", out)
        self.assertNotIn("win_only.png", out)

    def test_extract_contextual_images_matches_same_block_and_nearby_lines(self):
        with tempfile.TemporaryDirectory() as tmp:
            attach_dir = Path(tmp) / "for_ai_attachments"
            attach_dir.mkdir(parents=True, exist_ok=True)
            img1 = attach_dir / "shot_block.png"
            img2 = attach_dir / "shot_below.png"
            img3 = attach_dir / "shot_unrelated.png"
            img1.write_bytes(b"png1")
            img2.write_bytes(b"png2")
            img3.write_bytes(b"png3")

            raw_body = """<!-- for_ai_block:b1 -->
상단 알림 배지 위치가 어긋나는 버그 수정
![사진](shot_block.png)

<!-- for_ai_block:b2 -->
사이드바 정렬 깨짐 수정

![사진](shot_below.png)

<!-- for_ai_block:b3 -->
무관한 완료 항목
![사진](shot_unrelated.png)"""
            selected = """- [ ] 상단 알림 배지 위치가 어긋나는 버그 수정
- [ ] 사이드바 정렬 깨짐 수정"""
            note = {"title": "UI 버그 모음", "imagePaths": [str(img1)], "attachments": []}
            ctx = sync_mod._extract_contextual_images(
                raw_body,
                selected,
                note,
                extra_search_dirs=[attach_dir],
            )
            refs = [c["ref"] for c in ctx]
            self.assertEqual(refs, ["shot_block.png", "shot_below.png"])
            self.assertEqual(ctx[0].get("localPath"), str(img1))
            self.assertEqual(ctx[1].get("localPath"), str(img2))

    def test_stage1_compact_raw_preserves_images_for_unchecked_items_and_drops_for_done(self):
        s1 = sync_mod._load_stage1_module()
        raw = """<!-- for_ai_block:b1 -->
- [x] 끝난 일
![사진](skip_me.png)

<!-- for_ai_block:b2 -->
새 요청 텍스트
![사진](keep_me.png)"""
        compacted = s1._compact_raw_for_stage1(raw)
        self.assertNotIn("skip_me.png", compacted)
        self.assertIn("<!-- for_ai_block:b2 -->", compacted)
        self.assertIn("![사진](keep_me.png)", compacted)

    def test_urgent_notes_receive_highest_priority_ahead_of_normal_mac_todos(self):
        self.assertTrue(sync_mod._is_urgent_note("[긴급] FocusFence 동기화 수정", ""))
        self.assertTrue(sync_mod._is_urgent_note("일반 제목", "긴급 수정 부탁"))
        self.assertTrue(sync_mod._is_urgent_note("[URGENT] fix", ""))
        self.assertFalse(sync_mod._is_urgent_note("일반 메모", "기능 개선 요청"))

        items = [
            {"_priority": 1, "_noteUpdatedMs": 3000, "id": "general"},
            {"_priority": 0, "_noteUpdatedMs": 2000, "id": "mac_todo"},
            {"_priority": -1, "_noteUpdatedMs": 1000, "id": "urgent"},
        ]
        items.sort(key=lambda x: (x.get("_priority", 1), -(x.get("_noteUpdatedMs") or 0)))
        self.assertEqual([x["id"] for x in items], ["urgent", "mac_todo", "general"])


class DualOsStatusGuardTests(unittest.TestCase):
    def test_last_marker_wins_over_stale_first_marker(self):
        body = (
            "<!-- for_ai_os_status: win=true, mac=false -->\n"
            "<!-- for_ai_os_status: win=false, mac=false -->\n"
        )
        r = sync_mod.evaluate_dual_os_status("t", body)
        self.assertFalse(r["windowsDone"])
        self.assertEqual(r["category"], "both_pending")

    def test_done_marker_does_not_hide_unchecked_windows_items(self):
        body = (
            "<!-- for_ai_os_status: win=true, mac=true -->\n"
            "## 🖥️ Windows 할 일 [Windows]\n"
            "- [x] 완료 항목\n"
            "- [ ] 아직 안 한 항목\n"
        )
        r = sync_mod.evaluate_dual_os_status("t", body)
        self.assertFalse(r["windowsDone"])
        self.assertTrue(r["macDone"])
        self.assertEqual(r["category"], "windows_todo")

    def test_unscoped_windows_checkbox_blocks_human_guided_ready(self):
        body = (
            "<!-- for_ai_os_status: win=true, mac=false -->\n"
            "<!-- for_ai_execution_mode: human_guided_ready -->\n"
            "- [ ] Windows status correction remains unverified\n"
        )
        r = sync_mod.evaluate_dual_os_status("AIEB", body)
        self.assertFalse(r["windowsDone"])
        self.assertEqual(r["category"], "both_pending")

    def test_done_marker_kept_when_all_items_checked(self):
        body = (
            "<!-- for_ai_os_status: win=true, mac=true -->\n"
            "## 🖥️ Windows 할 일 [Windows]\n"
            "- [x] a\n"
            "## 🍎 Mac 할 일 [Mac]\n"
            "- [x] b\n"
        )
        r = sync_mod.evaluate_dual_os_status("t", body)
        self.assertEqual(r["category"], "both_completed")

    def test_unchecked_mac_or_ios_item_blocks_mac_done(self):
        body = (
            "<!-- for_ai_os_status: win=true, mac=true -->\n"
            "## 📱 iOS 할 일 [iOS]\n"
            "- [ ] iOS 대기\n"
        )
        r = sync_mod.evaluate_dual_os_status("t", body)
        self.assertFalse(r["macDone"])
        self.assertEqual(r["category"], "mac_todo")

    def test_plain_bullets_under_windows_block_done_status(self):
        body = (
            "<!-- for_ai_os_status: win=true, mac=false -->\n"
            "## 🖥️ Windows 할 일 [Windows]\n"
            "- AIEB: 독서·스킬트리 시각화\n"
        )
        r = sync_mod.evaluate_dual_os_status("t", body)
        self.assertFalse(r["windowsDone"])
        self.assertEqual(r["category"], "both_pending")

    def test_noop_bullet_does_not_block_done_status(self):
        body = (
            "<!-- for_ai_os_status: win=true, mac=true -->\n"
            "## 🖥️ Windows 할 일 [Windows]\n"
            "- (없음)\n"
        )
        r = sync_mod.evaluate_dual_os_status("t", body)
        self.assertEqual(r["category"], "both_completed")

    def test_emergency_keyword_sets_urgent_priority(self):
        self.assertTrue(sync_mod._is_urgent_note("emergency fix", "please check"))
        self.assertTrue(sync_mod._is_urgent_note("note", "emergeny priority"))

    def test_rust_ipc_envelope_and_loopback_nodelay_roundtrip(self):
        from http.server import BaseHTTPRequestHandler, HTTPServer
        import threading

        env = sync_mod.build_onlychat_ipc_envelope(
            "route_feedback",
            {"noteId": "n_ipc", "target": "mac"},
            source="for_ai",
            target="only_chat",
            router_target="aieb",
        )
        self.assertEqual(env["v"], 1)
        self.assertEqual(env["source"], "for_ai")
        self.assertEqual(env["target"], "only_chat")
        self.assertEqual(env["router"], "aieb")
        self.assertTrue(env["rustCore"])
        self.assertEqual(env["payload"]["noteId"], "n_ipc")

        status = sync_mod.rust_migration_pipeline_status()
        self.assertTrue(status["rust_ipc_available"])
        self.assertTrue(status["stages"][2]["active"])

        received = []

        class _Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(length).decode("utf-8")
                received.append((self.path, json.loads(raw)))
                body = json.dumps({"ok": True, "added": 1, "coalesced": 0, "skipped": 0, "pendingCount": 1}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format, *args):
                return

        server = HTTPServer(("127.0.0.1", 0), _Handler)
        port = server.server_address[1]
        t = threading.Thread(target=server.handle_request, daemon=True)
        t.start()
        try:
            probe = sync_mod.probe_onlychat_ipc_rust(tcp_port=port, timeout_ms=500)
            self.assertIsNotNone(probe)
            self.assertTrue(probe["available"])
            self.assertEqual(probe["transport"], "tcp_loopback_nodelay")
        finally:
            server.server_close()

        server2 = HTTPServer(("127.0.0.1", 0), _Handler)
        port2 = server2.server_address[1]
        t2 = threading.Thread(target=server2.handle_request, daemon=True)
        t2.start()
        try:
            res = sync_mod.post_to_onlychat(
                f"http://127.0.0.1:{port2}",
                "tok-test",
                [{"id": "n1", "appId": "only_chat", "title": "IPC", "message": "test"}],
            )
            self.assertTrue(res["ok"])
            self.assertEqual(res["added"], 1)
            self.assertEqual(received[0][0], "/api/forai-feedback/ingest")
        finally:
            server2.server_close()

    def test_plover_steno_note_attaches_low_cost_aieb_routing_profile_and_forwards_legacy(self):
        state = {"schemaVersion": 2, "notes": {}, "ackedHandoffs": []}
        with mock.patch.object(sync_mod, "current_platform", return_value="mac"), \
             mock.patch.object(sync_mod, "_load_inbox_entries", return_value={}), \
             mock.patch.object(sync_mod, "_load_inbox_statuses", return_value={}):
            items, _ = sync_mod.collect_candidates(
                {
                    "notes": [
                        {
                            "id": "n_plover_tutor",
                            "title": "속기 키보드 튜터",
                            "body": "Plover 4.0 첫 자음 입력 질문이 있습니다.",
                            "updatedAt": "2026-12-07T01:00:00Z",
                        }
                    ]
                },
                {"handoffs": []},
                state,
                idle_seconds=0,
                include_initial=True,
                now_ms=1_800_000_000_000,
            )
        self.assertEqual(len(items), 1)
        item = items[0]
        self.assertEqual(item["appId"], "plover_steno")
        self.assertEqual(item["routerTarget"], "aieb")
        self.assertEqual(item["routingProfile"]["profileId"], "plover_steno_tutor_low_cost")
        self.assertEqual(item["routingProfile"]["onlyChatPort"], 8899)
        self.assertEqual(item["accountRouterModelSelection"], "qwen2.5:3b")

        legacy = sync_mod._item_to_legacy_feedback(item)
        self.assertEqual(legacy["accountRouterModelSelection"], "qwen2.5:3b")
        self.assertEqual(legacy["routingProfile"]["profileId"], "plover_steno_tutor_low_cost")
        self.assertEqual(legacy["selectedRoute"]["selectedModel"], "qwen2.5:3b")

    def test_rust_pyo3_chunk_diff_parity(self):
        self.assertTrue(sync_mod.chunk_diff_rust_available())
        sample_v1 = (
            "# 첫 번째 섹션\r\n"
            + ("한글 테스트 문장입니다. 😀\n" * 60)
            + "\n## 두 번째 섹션\n"
            + ("두번째 본문 라인입니다.\n" * 50)
        )
        sample_v2 = (
            "# 첫 번째 섹션\n"
            + ("한글 테스트 문장입니다. 😀\n" * 60)
            + "\n## 두 번째 섹션\n"
            + ("수정된 본문 라인입니다!\n" * 30)
        )

        rust_chunks = sync_mod.split_chunks(sample_v1, 500)
        py_chunks = sync_mod._split_chunks_py(sample_v1, 500)
        self.assertEqual(rust_chunks, py_chunks)
        self.assertGreater(len(rust_chunks), 1)

        rust_diff = sync_mod.diff_chunks(rust_chunks, sample_v2, 999_000)
        py_diff = sync_mod._diff_chunks_py(py_chunks, sample_v2, 999_000)
        self.assertEqual(rust_diff, py_diff)

    def test_rust_core_batch_split_retry_and_ipc_parity(self):
        self.assertTrue(sync_mod.rust_engine_available())

        items = [
            {"id": f"i{k}", "text": "x" * 700, "lastBody": "ignored"}
            for k in range(6)
        ]
        rust_batches = sync_mod._plan_ingest_batches(items, max_batch_bytes=2000)
        with mock.patch.object(sync_mod, "plan_batch_splits_rust", return_value=None):
            py_batches = sync_mod._plan_ingest_batches(items, max_batch_bytes=2000)
        self.assertEqual(rust_batches, py_batches)

        payload = {"noteId": "n-parity", "appId": "only_chat"}
        rust_env = sync_mod.build_onlychat_ipc_envelope("ingest_feedback", payload)
        with mock.patch.object(sync_mod, "_load_rust_lib", return_value=None):
            py_env = sync_mod.build_onlychat_ipc_envelope("ingest_feedback", payload)
        for key in ("v", "source", "target", "router", "action", "payload"):
            self.assertEqual(rust_env[key], py_env[key])
        self.assertTrue(rust_env["rustCore"])
        self.assertFalse(py_env["rustCore"])

        now_ms = 1_800_000_000_000
        for failure_reason in (
            "HTTP 429 rate limit exceeded",
            "socket timeout while reading",
            "policy_violation: blocked",
        ):
            entry = {
                "status": "failed",
                "failureReason": failure_reason,
                "updatedAt": "2026-12-01T00:00:00Z",
            }
            inbox_statuses = {"k1": "failed"}
            inbox_entries = {"k1": entry}
            rust_meta = {}
            rust_res = sync_mod._effective_inbox_status(
                "k1",
                inbox_statuses,
                inbox_entries,
                now_ms=now_ms,
                synced_at_ms=now_ms - (1500 * 1000),
                transient_retry_count=0,
                out_retry_meta=rust_meta,
            )
            py_meta = {}
            with mock.patch.object(sync_mod, "classify_inbox_retry_rust", return_value=None):
                py_res = sync_mod._effective_inbox_status(
                    "k1",
                    inbox_statuses,
                    inbox_entries,
                    now_ms=now_ms,
                    synced_at_ms=now_ms - (1500 * 1000),
                    transient_retry_count=0,
                    out_retry_meta=py_meta,
                )
            self.assertEqual(rust_res, py_res)

    def test_checkbox_wrapped_model_run_footer_is_ignored_in_pending_sections(self):
        body = (
            "## 🖥️ Windows 할 일 [Windows]\n"
            "## 🍎 Mac 할 일 [Mac]\n"
            "- [ ] 모델/실행: gemini-4-hydrogen-low (run:745b9245) | 갱신: 2026-12-02 14:49 (Windows)\n"
        )
        self.assertTrue(
            sync_mod._is_auto_footer_item(
                "- [ ] 모델/실행: gemini-4-hydrogen-low (run:745b9245) | 갱신: 2026-12-02 14:49 (Windows)"
            )
        )
        win_pending, mac_pending = sync_mod.pending_checkbox_sections(body)
        self.assertFalse(win_pending)
        self.assertFalse(mac_pending)

    def test_post_to_onlychat_rechecks_account_chain_priority_fallback_and_recovery(self):
        with tempfile.TemporaryDirectory() as td:
            res_path = Path(td) / "resolutions.json"
            rank1_auth_required = {"flag": True}
            posted_items = []

            class _FakeResp:
                def __init__(self, obj):
                    self._raw = json.dumps(obj).encode("utf-8")

                def read(self):
                    return self._raw

                def __enter__(self):
                    return self

                def __exit__(self, *args):
                    return False

            def fake_urlopen(req, timeout=15):
                url = req.full_url
                if url == "http://127.0.0.1:18880/api/v1/account-chain":
                    return _FakeResp(
                        {
                            "revision": 99,
                            "thresholdPercent": 10,
                            "accounts": [
                                {
                                    "id": "acc-1",
                                    "rank": 1,
                                    "enabled": True,
                                    "provider": "chatgpt-plan",
                                    "model": "gpt-6-luna",
                                    "remainingPercent": None,
                                    "availability": "authentication_required"
                                    if rank1_auth_required["flag"]
                                    else "available",
                                },
                                {
                                    "id": "acc-2",
                                    "rank": 2,
                                    "enabled": True,
                                    "provider": "antigravity-cli",
                                    "model": "gemini-4-hydrogen-medium",
                                    "remainingPercent": 85,
                                    "availability": "available",
                                },
                            ],
                        }
                    )
                if url.endswith("/api/forai-feedback/ingest"):
                    body = json.loads(req.data.decode("utf-8"))
                    posted_items.extend(body["items"])
                    return _FakeResp({"ok": True, "added": 1, "coalesced": 0, "skipped": 0, "pendingCount": 1})
                raise sync_mod.urllib.error.HTTPError(url, 404, "Not Found", {}, None)

            def make_item(auto_recover=True, allow_fallback=True):
                return {
                    "id": "item-1",
                    "noteId": "note-1",
                    "appId": "for_ai",
                    "title": "Test",
                    "text": "Verify account chain",
                    "accountRouterModelSelection": "gpt-6-luna",
                    "accountPriorityOrder": ["acc-1", "acc-2"],
                    "taskRouting": {
                        "configuredAccountRouterModelSelection": "gpt-6-luna",
                        "accountRouterModelSelection": "gpt-6-luna",
                        "enableAccountFallback": allow_fallback,
                        "autoRecoverPrimaryAccount": auto_recover,
                    },
                }

            with mock.patch.object(sync_mod, "_ACCOUNT_CHAIN_RESOLUTIONS_PATH", res_path), mock.patch.object(
                sync_mod.urllib.request, "urlopen", side_effect=fake_urlopen
            ):
                # 1) Rank 1 auth_required -> falls back to Rank 2
                sync_mod.post_to_onlychat("http://127.0.0.1:8899", "tok", [make_item(auto_recover=True)])
                self.assertEqual(posted_items[0]["accountRouterModelSelection"], "gemini-4-hydrogen-medium")
                self.assertTrue(posted_items[0]["selectedRoute"]["isFallback"])

                # 2) Rank 1 recovers, autoRecover=False -> sticky fallback
                rank1_auth_required["flag"] = False
                sync_mod.post_to_onlychat("http://127.0.0.1:8899", "tok", [make_item(auto_recover=False)])
                self.assertEqual(posted_items[1]["accountRouterModelSelection"], "gemini-4-hydrogen-medium")
                self.assertEqual(posted_items[1]["selectedRoute"]["reason"], "fallback_sticky_auto_recover_disabled")

                # 3) autoRecover=True -> recovers to Rank 1
                sync_mod.post_to_onlychat("http://127.0.0.1:8899", "tok", [make_item(auto_recover=True)])
                self.assertEqual(posted_items[2]["accountRouterModelSelection"], "gpt-6-luna")
                self.assertTrue(posted_items[2]["selectedRoute"]["recovered"])
                self.assertEqual(posted_items[2]["selectedRoute"]["reason"], "recovered_to_primary_rank")


if __name__ == "__main__":
    unittest.main()
