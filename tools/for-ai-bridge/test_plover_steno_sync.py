import argparse
import io
import json
import sys
import tempfile
import time
import unittest
import zipfile
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

BRIDGE_DIR = Path(__file__).resolve().parent
if str(BRIDGE_DIR) not in sys.path:
    sys.path.insert(0, str(BRIDGE_DIR))

import plover_steno_sync as pss


class PloverStenoSyncTests(unittest.TestCase):
    def test_pull_fetches_windows_handoffs_and_plover_notes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "plover_sync"
            downloaded_target = out_dir / "handoffs" / "hof-win-1" / "patch.diff"

            def fake_api(method: str, path: str, token: str, payload=None, timeout: int = 45):
                if path == "/api/user/notes-sync":
                    return {
                        "revision": 42,
                        "notes": [
                            {
                                "id": "note-steno-1",
                                "title": "속기 키보드 개발 현황",
                                "body": "Windows plover_steno 입력기 테스트 완료",
                                "updatedAt": "2026-12-07T01:00:00Z",
                            },
                            {
                                "id": "note-other",
                                "title": "포모도로 타이머",
                                "body": "unrelated note",
                                "updatedAt": "2026-12-07T01:00:00Z",
                            },
                        ],
                    }
                if path.startswith("/api/for-ai/handoffs"):
                    return {
                        "handoffs": [
                            {
                                "id": "hof-win-1",
                                "title": "Windows plover_steno keymap update",
                                "project": "plover_steno",
                                "sourcePlatform": "windows",
                                "targetPlatform": "mac",
                                "status": "pending",
                                "instructions": "Apply new Korean steno chord table.",
                                "attachments": [{"name": "patch.diff", "sizeBytes": 128}],
                                "updatedAt": "2026-12-07T02:00:00Z",
                            },
                            {
                                "id": "hof-other",
                                "title": "Other app",
                                "project": "secom",
                                "sourcePlatform": "windows",
                                "targetPlatform": "mac",
                                "status": "pending",
                                "instructions": "ignore",
                                "attachments": [],
                            },
                        ]
                    }
                raise AssertionError(f"Unexpected API call: {method} {path}")

            def fake_download(token: str, att, target_dir: Path) -> Path:
                target_dir.mkdir(parents=True, exist_ok=True)
                downloaded_target.write_text("diff --git a/x b/x\n", encoding="utf-8")
                return downloaded_target

            args = argparse.Namespace(
                out=str(out_dir),
                all_targets=False,
                windows_only=True,
                skip_download=False,
                forward_onlychat=False,
                onlychat_url=None,
            )
            buf = io.StringIO()
            with mock.patch.object(pss, "current_platform", return_value="mac"), \
                 mock.patch.object(pss, "_active_rate_limit_retry_at_ms", return_value=None), \
                 mock.patch.object(pss, "discover_bluecloud_token", return_value="tok"), \
                 mock.patch.object(pss, "api_request", side_effect=fake_api), \
                 mock.patch.object(pss, "download_attachment", side_effect=fake_download), \
                 redirect_stdout(buf):
                rc = pss.cmd_pull(args)

            self.assertEqual(rc, 0)
            res = json.loads(buf.getvalue())
            self.assertTrue(res["ok"])
            self.assertEqual(res["handoffCount"], 1)
            self.assertEqual(res["newlyPulledCount"], 1)
            self.assertEqual(res["noteCount"], 1)

            snap = json.loads((out_dir / "windows_updates.json").read_text(encoding="utf-8"))
            self.assertEqual(snap["handoffs"][0]["id"], "hof-win-1")
            self.assertEqual(snap["handoffs"][0]["downloadedFiles"], [str(downloaded_target)])
            self.assertEqual(snap["notes"][0]["id"], "note-steno-1")
            md_text = (out_dir / "windows_updates.md").read_text(encoding="utf-8")
            self.assertIn("Windows plover_steno keymap update", md_text)
            self.assertIn("속기 키보드 개발 현황", md_text)

    def test_pull_respects_http_429_rate_limit_backoff(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "plover_sync"
            args = argparse.Namespace(
                out=str(out_dir),
                all_targets=False,
                windows_only=False,
                skip_download=True,
                forward_onlychat=False,
                onlychat_url=None,
            )
            buf = io.StringIO()
            with mock.patch.object(pss, "current_platform", return_value="mac"), \
                 mock.patch.object(pss, "_active_rate_limit_retry_at_ms", return_value=None), \
                 mock.patch.object(pss, "discover_bluecloud_token", return_value="tok"), \
                 mock.patch.object(pss, "api_request", side_effect=RuntimeError("HTTP 429: rate limited")), \
                 redirect_stdout(buf):
                rc = pss.cmd_pull(args)

            self.assertEqual(rc, 0)
            res = json.loads(buf.getvalue())
            self.assertEqual(res["status"], "rate_limit_backoff")
            state = json.loads((out_dir / "plover_steno_sync_state.json").read_text(encoding="utf-8"))
            self.assertGreater(state["blueCloudBackoffUntilMs"], int(time.time() * 1000))

    def test_push_packages_directory_and_completes_source_handoff(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            out_dir = tmp_path / "plover_sync"
            src_dir = tmp_path / "mac_plover_patch"
            src_dir.mkdir(parents=True)
            (src_dir / "tutor_plan.md").write_text("# Tutor Plan\n- Checkpoint 1\n", encoding="utf-8")
            (src_dir / "__pycache__").mkdir()
            (src_dir / "__pycache__" / "junk.pyc").write_bytes(b"123")

            uploaded_zip_contents = {}

            def fake_upload(token: str, path_str: str, storage_pref: str = "auto"):
                zp = Path(path_str)
                self.assertTrue(zp.exists())
                with zipfile.ZipFile(zp, "r") as zf:
                    uploaded_zip_contents["names"] = zf.namelist()
                return {"storage": "bluecloud_blob", "name": zp.name, "sizeBytes": zp.stat().st_size}

            api_calls = []

            def fake_api(method: str, path: str, token: str, payload=None, timeout: int = 45):
                api_calls.append((method, path, payload))
                if method == "POST" and path == "/api/for-ai/handoffs":
                    return {"handoff": {"id": "hof-mac-99", "title": payload["title"], "project": payload["project"]}}
                if method == "PATCH" and path == "/api/for-ai/handoffs/hof-win-1":
                    return {"ok": True, "status": "completed"}
                raise AssertionError(f"Unexpected call: {method} {path}")

            args = argparse.Namespace(
                out=str(out_dir),
                to="windows",
                title="Mac -> Windows tutor & checkpoint spec",
                instructions="Review tutor_plan.md and merge.",
                instructions_file=None,
                note_id="ff70e16d-1dc7-4ced-a6fd-d3abd609316f",
                attach=[str(src_dir)],
                storage="auto",
                notify_mailbox=False,
                complete_handoff="hof-win-1",
                complete_summary="Reviewed on Mac and pushed back.",
            )
            buf = io.StringIO()
            with mock.patch.object(pss, "current_platform", return_value="mac"), \
                 mock.patch.object(pss, "_active_rate_limit_retry_at_ms", return_value=None), \
                 mock.patch.object(pss, "discover_bluecloud_token", return_value="tok"), \
                 mock.patch.object(pss, "upload_attachment", side_effect=fake_upload), \
                 mock.patch.object(pss, "api_request", side_effect=fake_api), \
                 redirect_stdout(buf):
                rc = pss.cmd_push(args)

            self.assertEqual(rc, 0)
            res = json.loads(buf.getvalue())
            self.assertTrue(res["ok"])
            self.assertEqual(res["handoff"]["id"], "hof-mac-99")
            self.assertEqual(res["packagedArchives"], ["directory_archive:mac_plover_patch.zip"])
            self.assertEqual(uploaded_zip_contents["names"], ["mac_plover_patch/tutor_plan.md"])
            self.assertEqual(api_calls[0][2]["project"], "plover_steno")
            self.assertEqual(api_calls[0][2]["sourcePlatform"], "mac")
            self.assertEqual(api_calls[0][2]["targetPlatform"], "windows")
            self.assertEqual(api_calls[1][0], "PATCH")

            outbox = json.loads((out_dir / "mac_outbox.json").read_text(encoding="utf-8"))
            self.assertEqual(outbox["lastPush"]["id"], "hof-mac-99")

    def test_inspect_and_status_offline(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "plover_sync"
            out_dir.mkdir(parents=True)
            (out_dir / "windows_updates.json").write_text(
                json.dumps(
                    {
                        "schemaVersion": 1,
                        "project": "plover_steno",
                        "fetchedAt": "2026-12-07T03:00:00Z",
                        "revision": 7,
                        "handoffs": [{"id": "h1", "title": "Win update", "sourcePlatform": "windows", "targetPlatform": "mac", "status": "pending", "downloadedFiles": []}],
                        "notes": [],
                    }
                ),
                encoding="utf-8",
            )
            buf_inspect = io.StringIO()
            with redirect_stdout(buf_inspect):
                rc1 = pss.cmd_inspect(argparse.Namespace(out=str(out_dir), json=True))
            self.assertEqual(rc1, 0)
            insp = json.loads(buf_inspect.getvalue())
            self.assertEqual(insp["snapshot"]["handoffs"][0]["id"], "h1")

            buf_status = io.StringIO()
            with redirect_stdout(buf_status):
                rc2 = pss.cmd_status(argparse.Namespace(out=str(out_dir), json=True))
            self.assertEqual(rc2, 0)
            st = json.loads(buf_status.getvalue())
            self.assertTrue(st["hasWindowsSnapshot"])
            self.assertEqual(st["project"], "plover_steno")

    def test_tutor_routing_profile_and_model_selection(self) -> None:
        prof = pss.get_plover_tutor_routing_profile()
        self.assertEqual(prof["profileId"], "plover_steno_tutor_low_cost")
        self.assertEqual(prof["onlyChatPort"], 8899)
        self.assertEqual(prof["routerTarget"], "aieb")
        self.assertEqual(prof["costTier"], "low_cost")
        self.assertIn("qwen2.5:3b", prof["preferredModels"])
        self.assertIn("claude-opus-5-5-high", prof["excludedExpensiveModels"])

        # Local Ollama healthy -> selects qwen2.5:3b
        status_local_ok = {
            "accountRouter": {
                "accounts": [
                    {
                        "id": "ollama-local",
                        "enabled": True,
                        "provider": "local-openai-compatible",
                        "model": "qwen2.5:3b",
                        "quotaThrottled": False,
                        "availability": "available",
                        "localAi": {"cooldownUntil": None},
                        "models": [{"id": "qwen2.5:3b"}],
                    },
                    {
                        "id": "ag-1",
                        "enabled": True,
                        "provider": "antigravity-cli",
                        "model": "gemini-4-hydrogen-low",
                        "quotaThrottled": False,
                        "availability": "available",
                        "models": [{"id": "gemini-4-hydrogen-low"}, {"id": "claude-opus-5-5-high"}],
                    },
                ]
            },
            "tiers": [],
            "routerModels": ["qwen2.5:3b", "gemini-4-hydrogen-low", "claude-opus-5-5-high"],
        }
        sel1 = pss.select_low_cost_tutor_model(status_local_ok)
        self.assertEqual(sel1["selectedModel"], "qwen2.5:3b")
        self.assertEqual(sel1["accountId"], "ollama-local")

        # Local Ollama in cooldown -> falls back to gemini-4-hydrogen-low, never claude-opus-5-5-high
        status_local_cooldown = {
            "accountRouter": {
                "accounts": [
                    {
                        "id": "ollama-local",
                        "enabled": True,
                        "provider": "local-openai-compatible",
                        "model": "qwen2.5:3b",
                        "quotaThrottled": False,
                        "availability": "available",
                        "localAi": {"cooldownUntil": 9999999999999},
                        "models": [{"id": "qwen2.5:3b"}],
                    },
                    {
                        "id": "ag-1",
                        "enabled": True,
                        "provider": "antigravity-cli",
                        "model": "gemini-4-hydrogen-low",
                        "quotaThrottled": False,
                        "availability": "available",
                        "models": [{"id": "gemini-4-hydrogen-low"}, {"id": "claude-opus-5-5-high"}],
                    },
                ]
            },
            "tiers": [],
            "routerModels": ["qwen2.5:3b", "gemini-4-hydrogen-low", "claude-opus-5-5-high"],
        }
        sel2 = pss.select_low_cost_tutor_model(status_local_cooldown)
        self.assertEqual(sel2["selectedModel"], "gemini-4-hydrogen-low")
        self.assertEqual(sel2["accountId"], "ag-1")

        # Accounts with request_rejected / quota_limited / authentication_required are skipped
        status_non_available = {
            "accountRouter": {
                "accounts": [
                    {
                        "id": "ollama-local",
                        "enabled": True,
                        "availability": "request_rejected",
                        "models": [{"id": "qwen2.5:3b"}],
                    },
                    {
                        "id": "ag-quota",
                        "enabled": True,
                        "availability": "quota_limited",
                        "models": [{"id": "gemini-4-hydrogen-low"}],
                    },
                    {
                        "id": "ag-auth",
                        "enabled": True,
                        "availability": "authentication_required",
                        "models": [{"id": "gemini-4-neon-low"}],
                    },
                    {
                        "id": "ag-healthy",
                        "enabled": True,
                        "provider": "account-router",
                        "availability": "available",
                        "models": [{"id": "gemini-4-carbon-low"}],
                    },
                ]
            },
            "tiers": [],
            "routerModels": ["qwen2.5:3b", "gemini-4-carbon-low"],
        }
        sel3 = pss.select_low_cost_tutor_model(status_non_available)
        self.assertEqual(sel3["selectedModel"], "gemini-4-carbon-low")
        self.assertEqual(sel3["accountId"], "ag-healthy")

    def test_tutor_query_envelope_and_cli_dry_run(self) -> None:
        env = pss.build_plover_tutor_query_envelope(
            question="STPH는 어떻게 치나요?",
            checkpoint_id="cp-02-first-chord",
            context="Windows Plover 4.0",
        )
        self.assertEqual(env["source"], "plover_steno")
        self.assertEqual(env["target"], "only_chat")
        self.assertEqual(env["router"], "aieb")
        self.assertEqual(env["action"], "tutor_query")
        self.assertEqual(env["payload"]["routingProfile"]["profileId"], "plover_steno_tutor_low_cost")

        buf_spec = io.StringIO()
        with redirect_stdout(buf_spec):
            rc_spec = pss.cmd_tutor_spec(argparse.Namespace(probe=False, onlychat_url=None))
        self.assertEqual(rc_spec, 0)
        spec_out = json.loads(buf_spec.getvalue())
        self.assertTrue(spec_out["ok"])
        self.assertEqual(spec_out["routingProfile"]["onlyChatPort"], 8899)

        buf_ask = io.StringIO()
        with mock.patch.object(pss, "discover_onlychat_endpoint", return_value=None):
            with redirect_stdout(buf_ask):
                rc_ask = pss.cmd_tutor_ask(
                    argparse.Namespace(
                        question="첫 단어 입력 연습 방법",
                        checkpoint="cp-03",
                        context="",
                        onlychat_url=None,
                        dry_run=True,
                    )
                )
        self.assertEqual(rc_ask, 0)
        ask_out = json.loads(buf_ask.getvalue())
        self.assertTrue(ask_out["ok"])
        self.assertTrue(ask_out["dryRun"])
        self.assertEqual(ask_out["item"]["appId"], "plover_steno")
        self.assertEqual(ask_out["item"]["routingProfile"]["routerTarget"], "aieb")

    def test_pull_mac_only_and_apply_zip_with_backup_and_complete(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            out_dir = tmp_path / "win_sync"
            src_pkg_dir = tmp_path / "plover_steno"
            (src_pkg_dir / "tutor").mkdir(parents=True)
            (src_pkg_dir / "tutor" / "course.json").write_text('{"checkpoint": 1}', encoding="utf-8")
            (src_pkg_dir / "README.md").write_text("new readme\n", encoding="utf-8")

            staging = tmp_path / "staging"
            zip_path, _ = pss._package_attachment_path(str(src_pkg_dir), staging)
            diff_file = out_dir / "handoffs" / "hof-mac-1" / "keymap.patch"

            target_repo = tmp_path / "windows_plover_repo"
            target_repo.mkdir(parents=True)
            (target_repo / "README.md").write_text("old readme\n", encoding="utf-8")

            patched_calls = []

            def fake_api(method: str, path: str, token: str, payload=None, timeout: int = 45):
                if method == "GET" and path == "/api/user/notes-sync":
                    return {"revision": 99, "notes": []}
                if method == "GET" and path.startswith("/api/for-ai/handoffs"):
                    return {
                        "handoffs": [
                            {
                                "id": "hof-mac-1",
                                "title": "Mac -> Windows tutor course update",
                                "project": "plover_steno",
                                "sourcePlatform": "mac",
                                "targetPlatform": "windows",
                                "status": "pending",
                                "instructions": "Apply tutor course files.",
                                "attachments": [
                                    {"name": "plover_steno.zip", "sizeBytes": zip_path.stat().st_size},
                                    {"name": "keymap.patch", "sizeBytes": 32},
                                ],
                                "updatedAt": "2026-12-07T03:00:00Z",
                            },
                            {
                                "id": "hof-win-self",
                                "title": "Windows own handoff",
                                "project": "plover_steno",
                                "sourcePlatform": "windows",
                                "targetPlatform": "windows",
                                "status": "pending",
                                "attachments": [],
                            },
                        ]
                    }
                if method == "PATCH" and path == "/api/for-ai/handoffs/hof-mac-1":
                    patched_calls.append((path, payload))
                    return {"handoff": {"id": "hof-mac-1", "status": "completed"}}
                raise AssertionError(f"Unexpected API call: {method} {path}")

            def fake_download(token: str, att, target_dir: Path) -> Path:
                target_dir.mkdir(parents=True, exist_ok=True)
                name = att["name"]
                dest = target_dir / name
                if name == "plover_steno.zip":
                    dest.write_bytes(zip_path.read_bytes())
                else:
                    dest.write_text("--- a/k\n+++ b/k\n", encoding="utf-8")
                return dest

            pull_buf = io.StringIO()
            with mock.patch.object(pss, "current_platform", return_value="windows"), \
                 mock.patch.object(pss, "_active_rate_limit_retry_at_ms", return_value=None), \
                 mock.patch.object(pss, "discover_bluecloud_token", return_value="tok"), \
                 mock.patch.object(pss, "api_request", side_effect=fake_api), \
                 mock.patch.object(pss, "download_attachment", side_effect=fake_download), \
                 redirect_stdout(pull_buf):
                rc_pull = pss.cmd_pull(
                    argparse.Namespace(
                        out=str(out_dir),
                        all_targets=False,
                        windows_only=False,
                        mac_only=True,
                        skip_download=False,
                        forward_onlychat=False,
                        onlychat_url=None,
                    )
                )
            self.assertEqual(rc_pull, 0)
            pull_res = json.loads(pull_buf.getvalue())
            self.assertEqual(pull_res["handoffCount"], 1)

            # Dry-run should not modify target_repo
            dry_buf = io.StringIO()
            with redirect_stdout(dry_buf):
                rc_dry = pss.cmd_apply(
                    argparse.Namespace(
                        out=str(out_dir),
                        handoff_id=None,
                        target=str(target_repo),
                        strip_root=True,
                        no_backup=False,
                        dry_run=True,
                        complete=False,
                        complete_summary=None,
                    )
                )
            self.assertEqual(rc_dry, 0)
            self.assertEqual((target_repo / "README.md").read_text(encoding="utf-8"), "old readme\n")
            self.assertFalse((target_repo / "tutor" / "course.json").exists())

            # Real apply + complete
            apply_buf = io.StringIO()
            with mock.patch.object(pss, "current_platform", return_value="windows"), \
                 mock.patch.object(pss, "discover_bluecloud_token", return_value="tok"), \
                 mock.patch.object(pss, "api_request", side_effect=fake_api), \
                 redirect_stdout(apply_buf):
                rc_apply = pss.cmd_apply(
                    argparse.Namespace(
                        out=str(out_dir),
                        handoff_id="hof-mac-1",
                        target=str(target_repo),
                        strip_root=True,
                        no_backup=False,
                        dry_run=False,
                        complete=True,
                        complete_summary="Applied on Windows",
                    )
                )
            self.assertEqual(rc_apply, 0)
            apply_res = json.loads(apply_buf.getvalue())
            self.assertEqual(apply_res["handoffId"], "hof-mac-1")
            self.assertEqual(len(apply_res["appliedFiles"]), 2)
            self.assertEqual(len(apply_res["patchFiles"]), 1)
            self.assertEqual(len(apply_res["backedUpFiles"]), 1)
            self.assertEqual((target_repo / "README.md").read_text(encoding="utf-8"), "new readme\n")
            self.assertEqual((target_repo / "tutor" / "course.json").read_text(encoding="utf-8"), '{"checkpoint": 1}')
            self.assertTrue((target_repo / ".plover_handoffs" / "hof-mac-1" / "keymap.patch").exists())
            self.assertEqual((out_dir / "backups" / "hof-mac-1" / "README.md").read_text(encoding="utf-8"), "old readme\n")
            self.assertEqual(len(patched_calls), 1)
            self.assertEqual(patched_calls[0][1]["status"], "completed")

    def test_apply_rejects_zip_path_traversal(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            out_dir = tmp_path / "sync"
            att_dir = out_dir / "handoffs" / "hof-evil"
            att_dir.mkdir(parents=True)
            evil_zip = att_dir / "evil.zip"
            with zipfile.ZipFile(evil_zip, "w") as zf:
                zf.writestr("../../outside.txt", "bad")

            pss._atomic_write_json(
                out_dir / "windows_updates.json",
                {
                    "schemaVersion": 1,
                    "handoffs": [
                        {
                            "id": "hof-evil",
                            "status": "pending",
                            "downloadedFiles": [str(evil_zip)],
                        }
                    ],
                },
            )
            target_repo = tmp_path / "target"
            with self.assertRaises(ValueError):
                pss.cmd_apply(
                    argparse.Namespace(
                        out=str(out_dir),
                        handoff_id="hof-evil",
                        target=str(target_repo),
                        strip_root=True,
                        no_backup=False,
                        dry_run=True,
                        complete=False,
                        complete_summary=None,
                    )
                )

    def test_beginner_onboarding_course_progression(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "course_ws"
            # Out-of-order blocked
            buf_block = io.StringIO()
            with redirect_stdout(buf_block):
                rc = pss.cmd_course(
                    argparse.Namespace(
                        out=str(out_dir),
                        verify="cp-04-first-word",
                        input="HRO",
                        reset=False,
                    )
                )
            self.assertEqual(rc, 1)
            self.assertFalse(json.loads(buf_block.getvalue())["passed"])

            for cp_id, inp in [
                ("cp-01-device-setup", "NKRO"),
                ("cp-02-home-position", "STPH"),
                ("cp-03-checkpoint-map", "ST"),
                ("cp-03-checkpoint-map", "AO"),
                ("cp-03-checkpoint-map", "FRPB"),
                ("cp-04-first-word", "HRO"),
            ]:
                buf = io.StringIO()
                with redirect_stdout(buf):
                    rc = pss.cmd_course(
                        argparse.Namespace(
                            out=str(out_dir),
                            verify=cp_id,
                            input=inp,
                            reset=False,
                        )
                    )
                self.assertEqual(rc, 0)
            final_res = json.loads(buf.getvalue())
            self.assertTrue(final_res["courseCompleted"])
            self.assertEqual(final_res["progress"]["firstWordInput"], "HRO")

    def test_push_handles_rate_limit_backoff_and_no_token(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "push_backoff_ws"
            args = argparse.Namespace(
                out=str(out_dir),
                title="Mac update",
                instructions="Test push",
                instructions_file=None,
                to="windows",
                attach=[],
                storage="auto",
                note_id=None,
                complete_handoff=None,
                complete_summary=None,
                notify_mailbox=False,
            )
            with mock.patch("for_ai_cross_os_sync._connector_connection_candidates", return_value=[]):
                with mock.patch.object(pss, "discover_bluecloud_token", side_effect=RuntimeError("missing token")):
                    buf_no_tok = io.StringIO()
                    with redirect_stdout(buf_no_tok):
                        rc_no_tok = pss.cmd_push(args)
                    self.assertEqual(rc_no_tok, 1)
                    self.assertEqual(json.loads(buf_no_tok.getvalue())["status"], "no_token")

                with (
                    mock.patch.object(pss, "discover_bluecloud_token", return_value="tok-123"),
                    mock.patch.object(pss, "api_request", side_effect=RuntimeError("HTTP 429 Too Many Requests")),
                ):
                    buf_429 = io.StringIO()
                    with redirect_stdout(buf_429):
                        rc_429 = pss.cmd_push(args)
                    self.assertEqual(rc_429, 0)
                    res_429 = json.loads(buf_429.getvalue())
                    self.assertEqual(res_429["status"], "rate_limit_backoff")
                    self.assertFalse(res_429["skippedBlueCloud"])

                # Subsequent push during active backoff skips Blue Cloud
                buf_skip = io.StringIO()
                with redirect_stdout(buf_skip):
                    rc_skip = pss.cmd_push(args)
                self.assertEqual(rc_skip, 0)
                res_skip = json.loads(buf_skip.getvalue())
                self.assertEqual(res_skip["status"], "rate_limit_backoff")
                self.assertTrue(res_skip["skippedBlueCloud"])


if __name__ == "__main__":
    unittest.main()
