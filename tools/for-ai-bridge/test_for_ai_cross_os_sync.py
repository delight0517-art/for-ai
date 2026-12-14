import argparse
import json
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

BRIDGE_DIR = Path(__file__).resolve().parent
if str(BRIDGE_DIR) not in sys.path:
    sys.path.insert(0, str(BRIDGE_DIR))

import for_ai_cross_os_sync as cross_sync


class ForAiCrossOsSyncBackoffTests(unittest.TestCase):
    def test_active_rate_limit_detects_connector_retry_at(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            conn_path = Path(tmp) / "connection.json"
            future_ms = int(time.time() * 1000) + 120_000
            conn_path.write_text(json.dumps({"retryAt": future_ms}), encoding="utf-8")
            detected = cross_sync._active_rate_limit_retry_at_ms(
                state={},
                connector_paths=[conn_path],
                now_ms=future_ms - 60_000,
            )
            self.assertEqual(detected, future_ms)

            expired = cross_sync._active_rate_limit_retry_at_ms(
                state={},
                connector_paths=[conn_path],
                now_ms=future_ms + 1_000,
            )
            self.assertIsNone(expired)

    def test_watch_handoffs_skips_bluecloud_during_connector_backoff(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            out_dir = tmp_path / "inbox"
            state_file = tmp_path / "state.json"
            future_ms = int(time.time() * 1000) + 300_000
            args = argparse.Namespace(
                once=True,
                out=str(out_dir),
                onlychat_url="http://127.0.0.1:1",
                state_file=str(state_file),
                min_chars=20,
            )
            with mock.patch.object(cross_sync, "_active_rate_limit_retry_at_ms", return_value=future_ms), \
                 mock.patch.object(cross_sync, "discover_onlychat_endpoint", return_value=None), \
                 mock.patch.object(cross_sync, "api_request", side_effect=AssertionError("must not call api_request")):
                rc = cross_sync.cmd_watch_handoffs(args)

            self.assertEqual(rc, 0)
            status = json.loads((out_dir / "handoff-inbox-status.json").read_text(encoding="utf-8"))
            self.assertEqual(status["status"], "rate_limit_backoff")
            self.assertTrue(status["skippedBlueCloud"])
            self.assertEqual(status["retryAt"], future_ms)

    def test_watch_handoffs_handles_http_429_and_records_backoff(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            out_dir = tmp_path / "inbox"
            state_file = tmp_path / "state.json"
            args = argparse.Namespace(
                once=True,
                out=str(out_dir),
                onlychat_url="http://127.0.0.1:1",
                state_file=str(state_file),
                min_chars=20,
            )
            with mock.patch.object(cross_sync, "_active_rate_limit_retry_at_ms", return_value=None), \
                 mock.patch.object(cross_sync, "discover_onlychat_endpoint", return_value=None), \
                 mock.patch.object(cross_sync, "discover_bluecloud_token", return_value="tok"), \
                 mock.patch.object(cross_sync, "api_request", side_effect=RuntimeError("HTTP 429 (/api/user/notes-sync): too many")):
                rc = cross_sync.cmd_watch_handoffs(args)

            self.assertEqual(rc, 0)
            saved_state = json.loads(state_file.read_text(encoding="utf-8"))
            self.assertGreater(saved_state["blueCloudBackoffUntilMs"], int(time.time() * 1000))
            status = json.loads((out_dir / "handoff-inbox-status.json").read_text(encoding="utf-8"))
            self.assertEqual(status["status"], "rate_limit_backoff")
            self.assertFalse(status["skippedBlueCloud"])


if __name__ == "__main__":
    unittest.main()
