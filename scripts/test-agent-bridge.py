#!/usr/bin/env python3
"""Exercise the real Swift hook process without changing any installed CLI settings."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

BINARY = str(Path(sys.argv.pop(1)).resolve()) if len(sys.argv) > 1 else str(Path.home() / "Library/Caches/menubarai-build/debug/MacUtils")


class BridgeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="mac-utils-bridge-")
        self.root = Path(self.tmp.name)
        self.env = dict(os.environ, MACUTILS_AGENT_DIR=str(self.root))
        self.children = []

    def tearDown(self):
        for child in self.children:
            if child.poll() is None:
                child.kill()
                child.wait()
        self.tmp.cleanup()

    def heartbeat(self):
        (self.root / "listener.json").write_text(json.dumps({"pid": os.getpid(), "time": time.time()}))

    def launch(self, provider="claude", event="PermissionRequest", tool="Bash", tool_input=None):
        child = subprocess.Popen([BINARY, "--agent-hook", provider], stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=self.env)
        self.children.append(child)
        payload = {"session_id": "../../test-session", "cwd": "/tmp/example-project",
                   "hook_event_name": event, "tool_name": tool,
                   "tool_input": tool_input or {"command": "printf 'hello'"}}
        child.stdin.write(json.dumps(payload).encode())
        child.stdin.close()
        child.stdin = None
        return child

    def request(self):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            files = list((self.root / "requests").glob("*.json"))
            if files:
                return files[0], json.loads(files[0].read_text())
            time.sleep(0.02)
        self.fail("Swift hook did not publish a request")

    def test_app_closed_does_not_intercept(self):
        child = self.launch()
        out, err = child.communicate(timeout=5)
        self.assertEqual(child.returncode, 0, err)
        self.assertEqual(out, b"")
        self.assertEqual(list((self.root / "requests").glob("*.json")), [])
        records = list((self.root / "sessions").glob("*.json"))
        self.assertEqual(len(records), 1)
        self.assertEqual(json.loads(records[0].read_text())["status"], "waiting")
        self.assertEqual(records[0].stat().st_mode & 0o777, 0o600)

    def test_live_approval_and_cleanup(self):
        for provider in ("claude", "codex"):
            with self.subTest(provider=provider):
                self.heartbeat()
                child = self.launch(provider)
                request_path, request = self.request()
                response = {"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": {"behavior": "deny", "message": "Test denial"}}}
                folder = self.root / "responses"
                folder.mkdir(exist_ok=True)
                (folder / (request["id"] + ".json")).write_text(json.dumps(response))
                out, err = child.communicate(timeout=5)
                self.assertEqual(child.returncode, 0, err)
                self.assertEqual(json.loads(out), response)
                self.assertFalse(request_path.exists())
                self.assertEqual(list(folder.glob("*.json")), [])

    def test_app_disappears_returns_to_terminal(self):
        self.heartbeat()
        child = self.launch()
        path, _ = self.request()
        (self.root / "listener.json").unlink()
        out, err = child.communicate(timeout=5)
        self.assertEqual(child.returncode, 0, err)
        self.assertEqual(out, b"")
        self.assertFalse(path.exists())

    def test_question_preserves_original_input(self):
        self.heartbeat()
        question = {"questions": [{"question": "Deploy where?", "options": [{"label": "Staging"}], "multiSelect": False}]}
        child = self.launch(event="PreToolUse", tool="AskUserQuestion", tool_input=question)
        path, request = self.request()
        self.assertEqual(json.loads(request["input"]), question)
        self.assertEqual(request["event"], "PreToolUse")
        (self.root / "listener.json").unlink()
        child.communicate(timeout=5)
        self.assertFalse(path.exists())

    def test_invalid_input_has_no_side_effects(self):
        result = subprocess.run([BINARY, "--agent-hook", "claude"], input=b'{"session_id":"x","hook_event_name":"not-an-event"}',
                                capture_output=True, env=self.env, timeout=5)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")
        self.assertFalse((self.root / "sessions").exists())

    def test_large_input_is_read_across_pipe_chunks(self):
        payload = {"session_id": "large", "cwd": "/tmp/project", "hook_event_name": "PreToolUse", "tool_name": "Edit",
                   "tool_input": {"old_string": "a" * 180_000, "new_string": "b" * 180_000}}
        result = subprocess.run([BINARY, "--agent-hook", "claude"], input=json.dumps(payload).encode(), capture_output=True, env=self.env, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(list((self.root / "sessions").glob("*.json"))), 1)

    def test_concurrent_hooks_preserve_session_history(self):
        children = [self.launch(event="PreToolUse") for _ in range(8)]
        for child in children:
            _, err = child.communicate(timeout=5)
            self.assertEqual(child.returncode, 0, err)
        records = list((self.root / "sessions").glob("*.json"))
        self.assertEqual(len(records), 1)
        self.assertEqual(len(json.loads(records[0].read_text())["history"]), 8)


if __name__ == "__main__":
    unittest.main()
