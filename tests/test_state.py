import json
import os
import select
import subprocess
import tempfile
import unittest
from pathlib import Path


class StateTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.private = self.root / "hermes-attention"
        self.private.mkdir(mode=0o700)
        self.state = self.private / "state.json"
        self.hook = Path(__file__).resolve().parents[1] / "attention.sh"
        for name, body in [("notify-send", "echo 12"), ("busctl", "exit 0")]:
            stub = self.root / name
            stub.write_text("#!/bin/sh\n" + body + "\n")
            stub.chmod(0o700)
        self.env = dict(os.environ, XDG_STATE_HOME=str(self.root), PATH=str(self.root) + ":" + os.environ["PATH"])

    def run_hook(self, *args, payload=None, check=True):
        return subprocess.run([self.hook, *args], env=self.env, input=json.dumps(payload),
                              capture_output=True, text=True, timeout=5, check=check)

    def request(self, **fields):
        self.run_hook(payload={"hook_event_name": "pre_approval_request", **fields})

    def read(self):
        return json.loads(self.run_hook("--read").stdout)

    def test_stale_generation_preserves_new_request(self):
        self.request(command="first")
        old = self.read()["generation"]
        self.request(command="next")
        self.run_hook("--clear-if", old)
        state = self.read()
        self.assertEqual(state["count"], 2)
        self.assertNotEqual(state["generation"], old)
        self.run_hook("--clear-if", state["generation"])
        self.assertFalse(self.read()["pending"])

    def test_watcher_sees_atomic_replacements(self):
        with subprocess.Popen([self.hook, "--watch"], env=self.env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as watcher:
            def read_update():
                self.assertTrue(select.select([watcher.stdout], [], [], 4)[0], "missing update")
                return json.loads(watcher.stdout.readline())
            try:
                self.assertIsNone(read_update())
                self.request(command="first")
                self.assertEqual(read_update()["command"], "first")
                self.request(command="second")
                self.assertEqual(read_update()["command"], "second")
            finally:
                watcher.stdin.close()
                watcher.wait(timeout=4)

    def test_limit_event_fields_and_saved_state(self):
        self.request(command="z" * 4000, session_key="a" * 4000, pattern_keys=["b" * 4000])
        state = self.read()
        self.assertEqual(len(state["command"]), 500)
        self.assertEqual(len(state["sessionKey"]), 128)
        self.assertLess(self.state.stat().st_size, 16384)
        self.request(command="z" * 65536)
        self.assertEqual(self.read(), state)
        self.state.write_bytes(b"x" * 16385)
        self.assertIsNone(self.read())
        self.request(command="new")
        self.assertEqual(self.read()["command"], "new")

    def test_refuse_redirected_state_and_lock(self):
        sentinel = self.root / "fixture"
        sentinel.write_text("fixture")
        sentinel.chmod(0o640)
        for name in ("state.json", "hook.lock"):
            path = self.private / name
            path.unlink(missing_ok=True)
            path.symlink_to(sentinel)
            result = self.run_hook(payload={"hook_event_name": "pre_approval_request"}, check=False)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(sentinel.read_text(), "fixture")
            self.assertEqual(sentinel.stat().st_mode & 0o777, 0o640)
            path.unlink()
