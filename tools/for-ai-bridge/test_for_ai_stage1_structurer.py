#!/usr/bin/env python3
"""Unit tests for Stage 1 raw-to-structured OS classifier & Blue Cloud peer-OS router."""

import sys
import unittest
from pathlib import Path
from unittest.mock import patch

BRIDGE_DIR = Path(__file__).resolve().parent
if str(BRIDGE_DIR) not in sys.path:
    sys.path.insert(0, str(BRIDGE_DIR))

import for_ai_onlychat_sync as sync_mod
import for_ai_stage1_structurer as s1


class ForAiStage1StructurerTests(unittest.TestCase):
    def test_needs_stage1_structuring_skips_short_and_structured_and_detects_raw(self):
        self.assertFalse(s1.needs_stage1_structuring("note", "3"))
        self.assertFalse(s1.needs_stage1_structuring("short", "짧음"))

        already_spec = (
            "# 📋 For AI 요구사항\n\n"
            "- [ ] Mac 동기화 점검\n"
            "- [ ] iOS 푸시 반영\n"
        )
        self.assertFalse(s1.needs_stage1_structuring("for ai", already_spec))

        colloquial = "for ai ios 앱에서 글을 쓰다가 중간에 사진삽입 해줘 윈도우 맥 다 마찬가지야"
        self.assertTrue(s1.needs_stage1_structuring("for ai", colloquial))

    def test_needs_stage1_detects_top_and_bottom_appends_and_ignores_auto_footer(self):
        structured = s1.render_structured_note(
            "원래 평상어 요청 본문입니다 테스트용",
            {
                "summaryTitle": "테스트 요청 정리",
                "primaryApp": "for_ai",
                "relatedApps": ["only_chat"],
                "appRelationSummary": "For AI 와 OnlyChat 연동 테스트",
                "windowsTasks": ["윈도우 작업 1"],
                "macTasks": [],
                "iosTasks": [],
            },
            s1.sha256_text("원래 평상어 요청 본문입니다 테스트용"),
        )
        self.assertFalse(s1.needs_stage1_structuring("테스트", structured))

        with_footer = (
            structured
            + "\n\n─── 🤖 Auto FOR AI 처리 현황 ───\n상태: 완료\n─────────────────────────────"
        )
        self.assertFalse(s1.needs_stage1_structuring("테스트", with_footer))
        with_checkbox_footer = (
            structured
            + "\n\n- [ ] ─── 🤖 Auto FOR AI 처리 현황 ───\n상태: 완료\n─────────────────────────────"
        )
        self.assertTrue(s1.strip_transient_footers(with_checkbox_footer).endswith("<!-- for_ai_stage1_end -->"))
        self.assertFalse(s1.needs_stage1_structuring("테스트", with_checkbox_footer))
        with_status_line = structured + "\n\n[Auto FOR AI 상태] Mac 완료 (Windows 대기)"
        self.assertFalse(s1.needs_stage1_structuring("테스트", with_status_line))

        with_orphan_meta = (
            structured.replace(
                "<!-- for_ai_stage1_end -->",
                "<!-- for_ai_stage1_end -->\n─────────────────────────────\n\n─────────────────────────────\n'''\n<!-- for_ai_stage1_end -->",
            )
            + "\n\n─────────────────────────────\n"
            + "상태: ⏸️ 확인필요 (워크스페이스 미매핑) | 프로젝트: secom\n"
            + "모델/실행: gemini-3.8-flash-low | 갱신: 2026-11-23 08:16 (Windows)\n"
            + "비고: 워크스페이스 'secom' 미매핑 — OnlyChat workspaceMap 연결 필요\n"
            + "상태: 📋 분석/트리아지 완료 (코드 쓰기 대기) | 프로젝트: focus_fence\n"
            + "- [ ] 상태: ⚠️ 검토필요 | 프로젝트: only_chat\n"
            + "─────────────────────────────"
        )
        self.assertFalse(s1.needs_stage1_structuring("테스트", with_orphan_meta))
        self.assertNotIn("검토필요", s1.strip_transient_footers(with_orphan_meta))

        appended_top = "추가로 맥에서도 알림 뜨게 해줘\n\n" + structured
        self.assertTrue(s1.needs_stage1_structuring("테스트", appended_top))
        extracted_top = s1.extract_raw_source_for_stage1(s1.strip_transient_footers(appended_top))
        self.assertIn("추가로 맥에서도 알림 뜨게 해줘", extracted_top)
        self.assertIn("원래 평상어 요청 본문입니다 테스트용", extracted_top)
        self.assertNotIn("## 📝 원문 (보존)", extracted_top)

        appended_bottom = structured + "\n\n아이폰 위젯에서도 바로 보이게 추가해줘"
        self.assertTrue(s1.needs_stage1_structuring("테스트", appended_bottom))
        extracted_bottom = s1.extract_raw_source_for_stage1(s1.strip_transient_footers(appended_bottom))
        self.assertIn("원래 평상어 요청 본문입니다 테스트용", extracted_bottom)
        self.assertIn("아이폰 위젯에서도 바로 보이게 추가해줘", extracted_bottom)

    def test_monotonic_utc_iso_handles_future_skewed_timestamp(self):
        future = "2099-05-01T10:00:00Z"
        bumped = s1._monotonic_utc_iso(future, now_iso="2026-11-25T06:00:00Z")
        self.assertEqual(bumped, "2099-05-01T10:00:01Z")

        past = "2020-01-01T00:00:00Z"
        now_res = s1._monotonic_utc_iso(past, now_iso="2026-11-25T06:00:00Z")
        self.assertEqual(now_res, "2026-11-25T06:00:00Z")

    def test_render_structured_note_windows_only_sets_mac_true_and_preserves_done(self):
        raw_text = "세콤 공고 필터 윈도우 전용으로 고쳐줘\n- [x] 기존 완료 작업"
        rendered = s1.render_structured_note(
            raw_text,
            {
                "summaryTitle": "세콤 공고 필터 개선",
                "primaryApp": "secom",
                "relatedApps": [],
                "appRelationSummary": "Windows 전용 Secom 알바 필터 보완",
                "windowsTasks": ["조치원 기준 대중교통 필터 임계값 검증 추가"],
                "macTasks": [],
                "iosTasks": [],
            },
            s1.sha256_text(raw_text),
            prior_body=raw_text,
        )
        self.assertIn("<!-- for_ai_os_status: win=false, mac=true -->", rendered)
        self.assertIn("## 🖥️ Windows 할 일 [Windows]", rendered)
        self.assertIn("- [x] 기존 완료 작업", rendered)
        self.assertIn("세콤 공고 필터 윈도우 전용으로 고쳐줘", rendered)
        self.assertTrue(rendered.endswith("<!-- for_ai_stage1_end -->"))

    def test_run_stage1_pass_mac_pushes_note_and_sends_windows_handoff_idempotently(self):
        notes_resp = {
            "revision": 10,
            "notes": [
                {
                    "id": "note-stage1-1",
                    "title": "",
                    "body": "세콤이랑 포모도로 윈도우랑 맥 둘다 연동되게 고쳐줘",
                    "updatedAt": "2099-11-25T08:00:00Z",
                }
            ],
        }
        state = {"notes": {}}
        mocked_structured = {
            "summaryTitle": "Secom·Pomodoro 크로스 OS 연동",
            "primaryApp": "pomodoro",
            "relatedApps": ["secom"],
            "appRelationSummary": "Windows Secom 및 Mac Pomodoro 일정 연동",
            "windowsTasks": ["Windows Secom 알바 일정 연동"],
            "macTasks": ["Mac Auto Pomodoro 일정 반영"],
            "iosTasks": [],
        }
        calls = []

        def fake_api(method, path, token, payload=None):
            calls.append((method, path, payload))
            if path == "/api/user/notes-sync":
                return {"ok": True, "revision": 11}
            if method == "GET" and path == "/api/for-ai/handoffs":
                return {"handoffs": []}
            if path == "/api/for-ai/handoffs":
                return {"ok": True, "handoff": {"id": "hof-win-1"}}
            return {}

        with patch.object(s1, "current_platform", return_value="mac"), \
             patch.object(s1, "structure_note_with_ai", return_value=mocked_structured), \
             patch.object(s1, "api_request", side_effect=fake_api):
            res1 = s1.run_stage1_pass(notes_resp, state, "tok", max_per_tick=5)
            # Second pass must be completely idempotent (no additional API calls).
            res2 = s1.run_stage1_pass(notes_resp, state, "tok", max_per_tick=5)

        self.assertEqual(len(res1["updatedNotes"]), 1)
        self.assertEqual(len(res1["dispatchedHandoffs"]), 1)
        self.assertEqual(res1["dispatchedHandoffs"][0]["to"], "windows")
        self.assertEqual(len(res2["updatedNotes"]), 0)
        self.assertEqual(
            [(c[0], c[1]) for c in calls],
            [
                ("POST", "/api/user/notes-sync"),
                ("GET", "/api/for-ai/handoffs"),
                ("POST", "/api/for-ai/handoffs"),
            ],
        )
        pushed_note = calls[0][2]["notes"][0]
        self.assertEqual(pushed_note["updatedAt"], "2099-11-25T08:00:01Z")
        self.assertEqual(pushed_note["title"], "Secom·Pomodoro 크로스 OS 연동")
        self.assertIn("stage1RawHash", state["notes"]["note-stage1-1"])
        self.assertIn("stage1WinHandoffHash", state["notes"]["note-stage1-1"])

    def test_run_stage1_pass_windows_sends_mac_handoff(self):
        notes_resp = {
            "revision": 20,
            "notes": [
                {
                    "id": "note-stage1-win",
                    "title": "메모",
                    "body": "맥이랑 아이폰에서 사진 중간 삽입 되게 해줘",
                    "updatedAt": "2026-11-25T06:00:00Z",
                }
            ],
        }
        state = {"notes": {}}
        mocked_structured = {
            "summaryTitle": "Mac·iOS 인라인 사진 삽입",
            "primaryApp": "for_ai",
            "relatedApps": [],
            "appRelationSummary": "Mac/iOS 에디터 본문 중간 인라인 이미지 삽입 지원",
            "windowsTasks": [],
            "macTasks": ["Mac 에디터 커서 위치 사진 삽입 지원"],
            "iosTasks": ["iOS 에디터 커서 위치 사진 삽입 지원"],
        }
        calls = []

        def fake_api(method, path, token, payload=None):
            calls.append((method, path, payload))
            if path == "/api/user/notes-sync":
                return {"ok": True, "revision": 21}
            if path == "/api/for-ai/handoffs":
                return {"ok": True, "handoff": {"id": "hof-mac-1"}}
            return {}

        with patch.object(s1, "current_platform", return_value="windows"), \
             patch.object(s1, "structure_note_with_ai", return_value=mocked_structured), \
             patch.object(s1, "api_request", side_effect=fake_api):
            res = s1.run_stage1_pass(notes_resp, state, "tok", max_per_tick=5)

        self.assertEqual(len(res["updatedNotes"]), 1)
        self.assertEqual(len(res["dispatchedHandoffs"]), 1)
        self.assertEqual(res["dispatchedHandoffs"][0]["to"], "mac")
        self.assertEqual(res["dispatchedHandoffs"][0]["tasks"], 2)
        self.assertIn("stage1MacHandoffHash", state["notes"]["note-stage1-win"])

    def test_preserve_stage1_fields_across_sync_baseline_update(self):
        state = {
            "notes": {
                "n1": {
                    "bodyHash": "old",
                    "stage1RawHash": "rhash",
                    "stage1PostHash": "phash",
                    "stage1WinHandoffHash": "whash",
                }
            }
        }
        meta = {
            "baselineUpdates": {
                "n1": {"bodyHash": "new", "syncedAt": 12345}
            }
        }
        dirty = sync_mod._apply_non_dispatch_state(state, meta, 55)
        self.assertTrue(dirty)
        self.assertEqual(state["notes"]["n1"]["stage1RawHash"], "rhash")
        self.assertEqual(state["notes"]["n1"]["stage1WinHandoffHash"], "whash")
        self.assertEqual(state["notes"]["n1"]["bodyHash"], "new")

    def test_run_sync_triggers_stage1_and_saves_state_on_windows_only_note(self):
        import argparse
        import json
        import tempfile

        notes_payload = {
            "username": "rogan",
            "revision": 30,
            "notes": [
                {
                    "id": "n_win_only",
                    "title": "",
                    "body": "윈도우 세콤 공고 필터 기준만 추가해줘 맥은 안함",
                    "updatedAt": "2020-01-01T00:00:00Z",
                }
            ],
        }
        mocked_structured = {
            "summaryTitle": "Windows 세콤 공고 필터 추가",
            "primaryApp": "secom",
            "relatedApps": [],
            "appRelationSummary": "Windows 전용 Secom 알바 필터 규칙 보강",
            "windowsTasks": ["조치원 기준 필터 조건 추가"],
            "macTasks": [],
            "iosTasks": [],
        }

        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / "state.json"
            args = argparse.Namespace(
                dry_run=False,
                once=True,
                onlychat_url=None,
                state_file=str(state_path),
                min_chars=15,
                idle_seconds=0,
                max_batch=5,
                boot_onlychat=False,
                baseline_only=False,
                force=True,
                skip_stage1=False,
            )

            def sync_api(method, path, token, payload=None):
                if method == "GET" and path == "/api/user/notes-sync":
                    return notes_payload
                if method == "GET" and path == "/api/for-ai/handoffs":
                    return {"handoffs": []}
                if path == "/api/user/notes-sync":
                    return {"ok": True, "revision": 31}
                if path == "/api/for-ai/handoffs":
                    return {"ok": True, "handoff": {"id": "hof-win-sync-1"}}
                return {}

            with patch.object(sync_mod, "discover_bluecloud_token", return_value="tok"), \
                 patch.object(sync_mod, "api_request", side_effect=sync_api), \
                 patch.object(s1, "current_platform", return_value="mac"), \
                 patch.object(s1, "structure_note_with_ai", return_value=mocked_structured), \
                 patch.object(s1, "api_request", side_effect=sync_api), \
                 patch.object(sync_mod, "ensure_onlychat_running") as boot_mock:
                rc = sync_mod.run_sync(args)

            self.assertEqual(rc, 0)
            boot_mock.assert_not_called()
            saved = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(saved["lastRevision"], 31)
            self.assertIn("stage1RawHash", saved["notes"]["n_win_only"])
            self.assertIn("stage1WinHandoffHash", saved["notes"]["n_win_only"])

    def test_inline_end_status_and_inline_auto_footer_ignored(self):
        structured = s1.render_structured_note(
            "원래 평상어 요청 본문입니다 인라인 테스트",
            {
                "summaryTitle": "인라인 푸터 테스트",
                "primaryApp": "detox",
                "relatedApps": ["focus_fence"],
                "appRelationSummary": "인라인 푸터 스트리핑 검증",
                "windowsTasks": ["윈도우 작업"],
                "macTasks": ["맥 작업"],
                "iosTasks": [],
            },
            s1.sha256_text("원래 평상어 요청 본문입니다 인라인 테스트"),
        )
        inline_status = structured.replace(
            "<!-- for_ai_stage1_end -->",
            "<!-- for_ai_stage1_end -->상태: ⚠️ 검토필요 | 프로젝트: focus_fence",
        )
        self.assertFalse(s1.needs_stage1_structuring("detox", inline_status))

        inline_auto_footer = (
            structured
            + "\ndetox 앱에서─── 🤖 Auto FOR AI 처리 현황 ───\n상태: 🔄 진행중\n─────────────────────────────"
        )
        self.assertFalse(s1.needs_stage1_structuring("detox", inline_auto_footer))

    def test_run_stage1_pass_skips_duplicate_pending_handoff(self):
        notes_resp = {
            "revision": 40,
            "notes": [
                {
                    "id": "n_dup",
                    "title": "detox",
                    "body": "디톡스랑 포모도로 연동 둘다 고쳐줘",
                    "updatedAt": "2026-11-25T08:00:00Z",
                }
            ],
        }
        state = {"notes": {}}
        mocked_structured = {
            "summaryTitle": "Detox·Pomodoro 연동",
            "primaryApp": "detox",
            "relatedApps": ["pomodoro"],
            "appRelationSummary": "크로스 OS 연동",
            "windowsTasks": ["Windows 와일드카드 차단 수정"],
            "macTasks": ["Mac 와일드카드 차단 수정"],
            "iosTasks": [],
        }
        existing_handoffs = [
            {
                "id": "hof-open-1",
                "noteId": "n_dup",
                "targetPlatform": "windows",
                "status": "pending",
                "title": "[1단계 · Win] 기존 열린 전달",
            }
        ]
        calls = []

        def fake_api(method, path, token, payload=None):
            calls.append((method, path))
            if path == "/api/user/notes-sync":
                return {"ok": True, "revision": 41}
            if path == "/api/for-ai/handoffs":
                raise AssertionError("Duplicate Stage 1 handoff must not be sent")
            return {}

        with patch.object(s1, "current_platform", return_value="mac"), \
             patch.object(s1, "structure_note_with_ai", return_value=mocked_structured), \
             patch.object(s1, "api_request", side_effect=fake_api):
            res = s1.run_stage1_pass(
                notes_resp,
                state,
                "tok",
                max_per_tick=5,
                existing_handoffs=existing_handoffs,
            )

        self.assertEqual(len(res["updatedNotes"]), 1)
        self.assertEqual(len(res["dispatchedHandoffs"]), 0)
        self.assertEqual(calls, [("POST", "/api/user/notes-sync")])
        self.assertIn("stage1WinHandoffHash", state["notes"]["n_dup"])

    def test_agy_auth_cooldown_helpers(self):
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as td:
            cpath = Path(td) / "cooldown.json"
            self.assertFalse(s1._is_agy_auth_cooldown_active(cpath))
            s1._set_agy_auth_cooldown(True, cpath)
            self.assertTrue(s1._is_agy_auth_cooldown_active(cpath))
            s1._set_agy_auth_cooldown(False, cpath)
            self.assertFalse(s1._is_agy_auth_cooldown_active(cpath))

    def test_compact_raw_for_stage1_dedupes_and_drops_completed(self):
        raw = (
            "- [x] 이미 끝난 작업\n"
            "와일드카드 차단 만들어줘\n"
            "와일드카드 차단 만들어줘\n"
            "와일드카드 차단 만들어줘\n"
            "- [ ] 새로 할 작업\n"
        )
        compacted = s1._compact_raw_for_stage1(raw)
        self.assertNotIn("이미 끝난 작업", compacted)
        self.assertEqual(compacted.count("와일드카드 차단 만들어줘"), 1)
        self.assertIn("새로 할 작업", compacted)

    def test_render_structured_note_human_guided_ready_and_preserved_by_sanitizer(self):
        rendered = s1.render_structured_note(
            "신규 결제/인증 UX 구조를 먼저 설계하고 컨펌 받으면서 구현해줘",
            {
                "summaryTitle": "결제·인증 UX 블루프린트",
                "primaryApp": "detox",
                "relatedApps": ["for_ai"],
                "appRelationSummary": "인간 컨펌 기반으로 단계별 구현",
                "executionMode": "human_guided",
                "humanInterventionReason": "외부 결제·인증 정책 결정이 필요해 자동 실행 대신 컨펌 대기",
                "feedbackPlan": ["1차 피드백 반영 및 플로우 확정", "단계별 코드 적용"],
                "blueprint": ["PaymentGate + AuthCoordinator 분리", "UI 상태 머신 정의"],
                "confirmQuestions": ["구독 요금제 티어 구성을 확정할까요?"],
                "windowsTasks": [],
                "macTasks": ["결제 게이트 초안 코드 작성"],
                "iosTasks": [],
            },
            raw_hash="abcdef123456",
        )
        self.assertIn("<!-- for_ai_execution_mode: human_guided_ready -->", rendered)
        self.assertIn("작업 착수 준비 완료!", rendered)
        self.assertIn("## 🤝 사람 개입 필요 사유", rendered)
        self.assertIn("## 🗺️ 앞으로의 계획 (피드백 반영)", rendered)
        self.assertIn("## 📐 작업 블루프린트 (Blueprint)", rendered)
        self.assertIn("## ✅ 인간 컨펌 체크포인트", rendered)

    def test_run_stage1_pass_human_guided_skips_windows_handoff(self):
        notes_resp = {
            "notes": [
                {
                    "id": "n_human_1",
                    "title": "아키텍처 설계",
                    "body": "새 기능 구조를 먼저 같이 설계하고 단계별로 컨펌하면서 진행하자 이건 자동실행 어려움",
                    "isDeleted": False,
                    "isCompleted": False,
                    "updatedAt": "2026-12-04T02:00:00Z",
                }
            ],
            "revision": 10,
        }
        state = {"notes": {}}
        fake_structured = {
            "summaryTitle": "아키텍처 블루프린트",
            "primaryApp": "for_ai",
            "relatedApps": [],
            "appRelationSummary": "사람과 AI 협업 설계",
            "executionMode": "human_guided",
            "humanInterventionReason": "핵심 UX 방향 결정 필요",
            "feedbackPlan": ["피드백 수렴", "단계별 구현"],
            "blueprint": ["모듈 A -> B 데이터 흐름"],
            "confirmQuestions": ["UI 배치 확인"],
            "windowsTasks": ["명시된 윈도우 작업"],
            "macTasks": ["Mac 모듈 작성"],
            "iosTasks": [],
        }
        calls = []

        def fake_api(method, path, token, payload=None):
            calls.append((method, path))
            return {"ok": True, "revision": 11}

        with patch.object(s1, "current_platform", return_value="mac"), \
             patch.object(s1, "structure_note_with_ai", return_value=fake_structured), \
             patch.object(s1, "api_request", side_effect=fake_api):
            res = s1.run_stage1_pass(notes_resp, state, "tok", dry_run=False)

        self.assertEqual(len(res["updatedNotes"]), 1)
        self.assertEqual(res["updatedNotes"][0]["executionMode"], "human_guided")
        self.assertEqual(len(res["dispatchedHandoffs"]), 0)
        self.assertEqual(calls, [("POST", "/api/user/notes-sync")])

    def test_collect_candidates_pauses_human_guided_until_confirmed(self):
        rendered = s1.render_structured_note(
            "초기 요구사항입니다 테스트",
            {
                "summaryTitle": "컨펌 대기 테스트",
                "primaryApp": "detox",
                "relatedApps": [],
                "appRelationSummary": "요약",
                "executionMode": "human_guided",
                "humanInterventionReason": "컨펌 필요",
                "feedbackPlan": ["계획 1"],
                "blueprint": ["설계 1"],
                "confirmQuestions": ["진행할까요?"],
                "windowsTasks": [],
                "macTasks": ["Mac 작업 1"],
                "iosTasks": [],
            },
            raw_hash="1234567890abcdef",
        )
        notes_resp_paused = {
            "notes": [
                {
                    "id": "n_hg_1",
                    "title": "컨펌 대기 노트",
                    "body": rendered,
                    "isDeleted": False,
                    "isCompleted": False,
                    "updatedAt": "2026-12-04T02:00:00Z",
                }
            ]
        }
        state = {"notes": {}}
        out_paused = {}
        with patch.object(sync_mod, "current_platform", return_value="mac"), \
             patch.object(sync_mod, "_load_inbox_entries", return_value={}):
            paused_items, _ = sync_mod.collect_candidates(
                notes_resp_paused,
                {"handoffs": []},
                state,
                idle_seconds=0,
                out_meta=out_paused,
            )
        self.assertEqual(len(paused_items), 0)
        self.assertTrue(
            out_paused["baselineUpdates"]["n_hg_1"].get("humanGuidedReady")
        )

        # Now user appends explicit confirmation after <!-- for_ai_stage1_end -->
        confirmed_body = rendered + "\n컨펌 완료, 진행해\n"
        notes_resp_confirmed = {
            "notes": [
                {
                    "id": "n_hg_1",
                    "title": "컨펌 대기 노트",
                    "body": confirmed_body,
                    "isDeleted": False,
                    "isCompleted": False,
                    "updatedAt": "2026-12-04T02:05:00Z",
                }
            ]
        }
        with patch.object(sync_mod, "current_platform", return_value="mac"), \
             patch.object(sync_mod, "_load_inbox_entries", return_value={}):
            confirmed_items, _ = sync_mod.collect_candidates(
                notes_resp_confirmed,
                {"handoffs": []},
                state,
                idle_seconds=0,
            )
        self.assertEqual(len(confirmed_items), 1)
        self.assertEqual(confirmed_items[0]["noteId"], "n_hg_1")


    def test_feature_spec_and_phase_ordering_rendered_in_auto_mode(self):
        import json
        from unittest import mock
        import for_ai_stage1_structurer as stage1
        fake_ai = json.dumps({
            "summaryTitle": "Doctor AI 기능 기획 및 순서 정렬",
            "primaryApp": "for_ai",
            "relatedApps": ["only_chat"],
            "appRelationSummary": "Doctor AI 진단 결과를 구조화해 자동 실행 효율을 높임",
            "featureGoal": "평상어 요청을 기능 명세와 의존성 순서로 변환한다.",
            "featureSpecs": [
                "입력: 평상어 노트 -> 출력: 기능 기획 명세 + 단계별 체크리스트",
                "완료 기준: 1~4단계 접두사 순서가 유지되어야 함",
            ],
            "executionOrder": [
                "1단계: [1. 기반/데이터] 스키마 정의",
                "2단계: [2. 핵심 로직] 정렬 로직 구현",
            ],
            "executionMode": "auto",
            "humanInterventionReason": "",
            "feedbackPlan": [],
            "blueprint": [],
            "confirmQuestions": [],
            "windowsTasks": [],
            "macTasks": [
                "[4. 검증/배포] 단위 테스트 실행",
                "[2. 핵심 로직] 정렬 함수 구현",
                "[1. 기반/데이터] JSON 스키마 확장",
                "[3. UI/연동] 마크다운 렌더링 연결",
            ],
            "iosTasks": [],
        }, ensure_ascii=False)
        with mock.patch.object(stage1, "_call_agy_text", return_value=fake_ai):
            structured = stage1.structure_note_with_ai("닥터 AI", "평상어 테스트")
        self.assertIsNotNone(structured)
        self.assertEqual(
            structured["macTasks"],
            [
                "[1. 기반/데이터] JSON 스키마 확장",
                "[2. 핵심 로직] 정렬 함수 구현",
                "[3. UI/연동] 마크다운 렌더링 연결",
                "[4. 검증/배포] 단위 테스트 실행",
            ],
        )
        rendered = stage1.render_structured_note("평상어 테스트", structured, "abc123def456")
        self.assertIn("## 🎯 기능 기획 명세 (Feature Spec)", rendered)
        self.assertIn("평상어 요청을 기능 명세와 의존성 순서로 변환한다.", rendered)
        self.assertIn("## 🔀 권장 작업 순서 (효율·정확성 기준)", rendered)


if __name__ == "__main__":
    unittest.main()
