#!/usr/bin/env python3
"""Tests for for_ai_updater.py, for_ai_mcp_registry.py, install.sh, update.sh, and uninstall.sh."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

BRIDGE_DIR = Path(__file__).resolve().parent
REPO_ROOT = BRIDGE_DIR.parent.parent
if str(BRIDGE_DIR) not in sys.path:
    sys.path.insert(0, str(BRIDGE_DIR))

import for_ai_mcp_registry as registry_mod  # noqa: E402
import for_ai_updater as updater_mod  # noqa: E402


def _git(cwd: Path, *args: str) -> str:
    proc = subprocess.run(
        ["git", "-C", str(cwd), *args],
        check=True,
        capture_output=True,
        text=True,
    )
    return proc.stdout.strip()


class UpdaterAndRegistryTests(unittest.TestCase):
    def test_check_and_apply_update_with_bare_remote(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bare = root / "remote.git"
            seed = root / "seed"
            local = root / "local"
            home = root / "for-ai-home"

            subprocess.run(["git", "init", "--bare", str(bare)], check=True, capture_output=True)
            subprocess.run(["git", "clone", str(bare), str(seed)], check=True, capture_output=True)
            _git(seed, "config", "user.name", "Test")
            _git(seed, "config", "user.email", "test@example.com")
            _git(seed, "checkout", "-b", "main")
            (seed / "VERSION").write_text("1.0.0+1\n", encoding="utf-8")
            (seed / "README.md").write_text("v1\n", encoding="utf-8")
            _git(seed, "add", ".")
            _git(seed, "commit", "-m", "initial")
            _git(seed, "push", "-u", "origin", "main")

            subprocess.run(["git", "clone", "--branch", "main", str(bare), str(local)], check=True, capture_output=True)

            env_patch = {
                "FOR_AI_HOME": str(home),
                "FOR_AI_REPO_DIR": str(local),
                "FOR_AI_UPDATE_STATE_FILE": str(home / "update-state.json"),
            }
            with patch.dict(os.environ, env_patch, clear=False):
                up_to_date = updater_mod.check_for_updates(local)
                self.assertTrue(up_to_date["ok"])
                self.assertFalse(up_to_date["updateAvailable"])
                self.assertEqual(up_to_date["localVersion"], "1.0.0+1")

                # Push a new commit to remote
                (seed / "VERSION").write_text("1.0.1+2\n", encoding="utf-8")
                (seed / "README.md").write_text("v2\n", encoding="utf-8")
                _git(seed, "add", ".")
                _git(seed, "commit", "-m", "release 1.0.1+2")
                _git(seed, "push", "origin", "main")

                avail = updater_mod.check_for_updates(local)
                self.assertTrue(avail["ok"])
                self.assertTrue(avail["updateAvailable"])
                self.assertEqual(avail["commitsBehind"], 1)
                self.assertEqual(avail["remoteVersion"], "1.0.1+2")

                # Dirty tree should skip safely without force
                (local / "dirty.txt").write_text("keep me\n", encoding="utf-8")
                skipped = updater_mod.apply_update(local, rebuild_rust=False, resync_install=False)
                self.assertFalse(skipped["ok"])
                self.assertEqual(skipped["status"], "skipped_dirty")
                (local / "dirty.txt").unlink()

                applied = updater_mod.apply_update(local, rebuild_rust=False, resync_install=False)
                self.assertTrue(applied["ok"])
                self.assertTrue(applied["updated"])
                self.assertEqual(applied["currentVersion"], "1.0.1+2")
                self.assertEqual((local / "VERSION").read_text(encoding="utf-8").strip(), "1.0.1+2")

                # Auto tick right after check should throttle cleanly
                throttled = updater_mod.run_auto_tick(repo_dir=local, interval_hours=6)
                self.assertTrue(throttled["ok"])
                self.assertTrue(throttled["skipped"])
                self.assertEqual(throttled["reason"], "checked_recently")

    def test_mcp_registry_preserves_unrelated_servers(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fake_home = Path(tmp)
            anti_cfg = fake_home / ".gemini" / "config" / "mcp_config.json"
            anti_cfg.parent.mkdir(parents=True, exist_ok=True)
            anti_cfg.write_text(
                json.dumps({"mcpServers": {"other-tool": {"command": "echo", "args": ["hi"]}}}),
                encoding="utf-8",
            )
            codex_cfg = fake_home / ".codex" / "config.toml"
            codex_cfg.parent.mkdir(parents=True, exist_ok=True)
            codex_cfg.write_text(
                '[mcp_servers.other-tool]\ncommand = "echo"\nargs = ["hi"]\n',
                encoding="utf-8",
            )

            reg = registry_mod.apply_mcp_registration(
                REPO_ROOT,
                remove=False,
                python_bin="/usr/bin/python3",
                node_bin="/usr/local/bin/node",
                home=fake_home,
            )
            self.assertTrue(reg["ok"])

            anti_after = json.loads(anti_cfg.read_text(encoding="utf-8"))
            self.assertIn("other-tool", anti_after["mcpServers"])
            self.assertIn("for-ai", anti_after["mcpServers"])
            self.assertIn("auto-for-ai", anti_after["mcpServers"])
            self.assertIn("for-ai-takeover", anti_after["mcpServers"])

            codex_after = codex_cfg.read_text(encoding="utf-8")
            self.assertIn("[mcp_servers.other-tool]", codex_after)
            self.assertIn("[mcp_servers.auto-for-ai]", codex_after)
            self.assertIn("[mcp_servers.for-ai-takeover]", codex_after)

            unreg = registry_mod.apply_mcp_registration(REPO_ROOT, remove=True, home=fake_home)
            self.assertTrue(unreg["ok"])
            anti_removed = json.loads(anti_cfg.read_text(encoding="utf-8"))
            self.assertIn("other-tool", anti_removed["mcpServers"])
            self.assertNotIn("auto-for-ai", anti_removed["mcpServers"])
            self.assertNotIn("for-ai-takeover", anti_removed["mcpServers"])
            self.assertNotIn("for-ai", anti_removed["mcpServers"])

            codex_removed = codex_cfg.read_text(encoding="utf-8")
            self.assertIn("[mcp_servers.other-tool]", codex_removed)
            self.assertNotIn("[mcp_servers.auto-for-ai]", codex_removed)

    def test_install_update_uninstall_scripts_end_to_end(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_home = root / "home"
            fake_home.mkdir(parents=True, exist_ok=True)
            (fake_home / ".gemini" / "config").mkdir(parents=True, exist_ok=True)
            (fake_home / ".gemini" / "config" / "mcp_config.json").write_text(
                '{"mcpServers": {"keep-me": {"command": "true", "args": []}}}\n',
                encoding="utf-8",
            )
            (fake_home / ".codex").mkdir(parents=True, exist_ok=True)
            (fake_home / ".codex" / "config.toml").write_text(
                '[mcp_servers.keep-me]\ncommand = "true"\nargs = []\n',
                encoding="utf-8",
            )

            # Build minimal repo clone from current workspace files into a bare remote
            bare = root / "bare.git"
            seed = root / "seed"
            subprocess.run(["git", "init", "--bare", str(bare)], check=True, capture_output=True)
            subprocess.run(["git", "clone", str(bare), str(seed)], check=True, capture_output=True)
            _git(seed, "config", "user.name", "Test")
            _git(seed, "config", "user.email", "test@example.com")
            _git(seed, "checkout", "-b", "main")

            for rel in (
                "install.sh",
                "uninstall.sh",
                "update.sh",
                "VERSION",
                "skills/auto-for-ai/SKILL.md",
                "tools/for-ai-connector/skills/for-ai-connect/SKILL.md",
                "tools/for-ai-bridge/auto_for_ai_mcp.py",
                "tools/for-ai-bridge/for_ai_takeover_mcp.py",
                "tools/for-ai-bridge/auto_for_ai_state.py",
                "tools/for-ai-bridge/for_ai_auto_doctor.py",
                "tools/for-ai-bridge/for_ai_hygiene.py",
                "tools/for-ai-bridge/for_ai_onlychat_sync.py",
                "tools/for-ai-bridge/for_ai_stage1_structurer.py",
                "tools/for-ai-bridge/for_ai_handoff.py",
                "tools/for-ai-bridge/for_ai_updater.py",
                "tools/for-ai-bridge/for_ai_mcp_registry.py",
                "tools/for-ai-connector/bridge.cjs",
                "tools/for-ai-connector/call-mcp.cjs",
                "tools/for-ai-connector/local_todo_write.py",
            ):
                src = REPO_ROOT / rel
                dst = seed / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src, dst)

            _git(seed, "add", ".")
            _git(seed, "commit", "-m", "seed")
            _git(seed, "push", "-u", "origin", "main")

            env = dict(os.environ)
            env["HOME"] = str(fake_home)
            env.pop("FOR_AI_HOME", None)
            env.pop("FOR_AI_REPO_DIR", None)
            env.pop("FOR_AI_UPDATE_STATE_FILE", None)

            install_res = subprocess.run(
                [
                    "bash",
                    str(seed / "install.sh"),
                    "--prefix",
                    str(fake_home / ".for-ai"),
                    "--bin-dir",
                    str(fake_home / ".local/bin"),
                    "--repo-url",
                    str(bare),
                    "--branch",
                    "main",
                    "--no-rust",
                    "--no-auto-update",
                ],
                env={**env, "FOR_AI_REPO_DIR": ""},
                capture_output=True,
                text=True,
            )
            # Clear script-local fallback by piping install.sh via stdin (simulates curl | bash)
            shutil.rmtree(fake_home / ".for-ai", ignore_errors=True)
            install_pipe = subprocess.run(
                [
                    "bash",
                    "-s",
                    "--",
                    "--prefix",
                    str(fake_home / ".for-ai"),
                    "--bin-dir",
                    str(fake_home / ".local/bin"),
                    "--repo-url",
                    str(bare),
                    "--branch",
                    "main",
                    "--no-rust",
                    "--no-auto-update",
                ],
                input=(seed / "install.sh").read_text(encoding="utf-8"),
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(install_pipe.returncode, 0, install_pipe.stderr + install_pipe.stdout)
            self.assertTrue((fake_home / ".for-ai/repo/.git").exists())
            self.assertTrue((fake_home / ".local/bin/for-ai-mcp").exists())
            self.assertTrue((fake_home / ".local/bin/for-ai-update").exists())
            self.assertTrue((fake_home / ".local/bin/for-ai-uninstall").exists())
            self.assertTrue((fake_home / ".gemini/config/skills/auto-for-ai/SKILL.md").exists())

            anti_cfg = json.loads((fake_home / ".gemini/config/mcp_config.json").read_text(encoding="utf-8"))
            self.assertIn("keep-me", anti_cfg["mcpServers"])
            self.assertIn("auto-for-ai", anti_cfg["mcpServers"])
            self.assertIn("for-ai-takeover", anti_cfg["mcpServers"])

            # Push update to remote and run installed `for-ai-update`
            (seed / "VERSION").write_text("9.9.9+999\n", encoding="utf-8")
            _git(seed, "add", "VERSION")
            _git(seed, "commit", "-m", "bump version")
            _git(seed, "push", "origin", "main")

            chk = subprocess.run(
                [str(fake_home / ".local/bin/for-ai-update"), "--check"],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(chk.returncode, 0, chk.stderr + chk.stdout)
            self.assertTrue(json.loads(chk.stdout)["updateAvailable"])

            upd = subprocess.run(
                [str(fake_home / ".local/bin/for-ai-update"), "--apply", "--no-rust"],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(upd.returncode, 0, upd.stderr + upd.stdout)
            upd_data = json.loads(upd.stdout)
            self.assertTrue(upd_data["updated"])
            self.assertEqual(upd_data["currentVersion"], "9.9.9+999")

            # Dry-run uninstall preserves everything
            dry = subprocess.run(
                [str(fake_home / ".local/bin/for-ai-uninstall"), "--dry-run"],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(dry.returncode, 0, dry.stderr + dry.stdout)
            self.assertTrue((fake_home / ".local/bin/for-ai-mcp").exists())

            # Real uninstall cleans up wrappers, repo, skills, and MCP entries while keeping unrelated servers
            uninst = subprocess.run(
                [str(fake_home / ".local/bin/for-ai-uninstall"), "--yes"],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(uninst.returncode, 0, uninst.stderr + uninst.stdout)
            self.assertFalse((fake_home / ".local/bin/for-ai-mcp").exists())
            self.assertFalse((fake_home / ".local/bin/for-ai-update").exists())
            self.assertFalse((fake_home / ".for-ai/repo").exists())
            self.assertFalse((fake_home / ".gemini/config/skills/auto-for-ai").exists())

            anti_after = json.loads((fake_home / ".gemini/config/mcp_config.json").read_text(encoding="utf-8"))
            self.assertIn("keep-me", anti_after["mcpServers"])
            self.assertNotIn("auto-for-ai", anti_after["mcpServers"])
            self.assertNotIn("for-ai-takeover", anti_after["mcpServers"])


if __name__ == "__main__":
    unittest.main()
