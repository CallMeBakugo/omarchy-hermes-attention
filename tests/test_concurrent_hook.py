import json
import os
import subprocess
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


class ConcurrentHookTest(unittest.TestCase):
    def test_each_response_clears_one_request(self):
        hook = Path(__file__).resolve().parents[1] / "attention.sh"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, body in [("notify-send", "echo 21"), ("busctl", "exit 0")]:
                stub = root / name
                stub.write_text("#!/bin/sh\n" + body + "\n")
                stub.chmod(0o700)
            env = dict(os.environ, XDG_RUNTIME_DIR=directory, PATH=directory + ":" + os.environ["PATH"])
            state = root / "hermes-attention" / "state.json"

            def emit(event):
                payload = json.dumps({"hook_event_name": event, "surface": "cli", "command": "example"})
                subprocess.run([hook], input=payload, text=True, env=env, check=True, timeout=30)

            with ThreadPoolExecutor(max_workers=8) as workers:
                list(workers.map(emit, ["pre_approval_request"] * 8))
                self.assertEqual(json.loads(state.read_text())["count"], 8)
                list(workers.map(emit, ["post_approval_response"] * 7))
                result = json.loads(state.read_text())
                self.assertTrue(result["pending"])
                self.assertEqual(result["count"], 1)
                emit("post_approval_response")
                self.assertFalse(json.loads(state.read_text())["pending"])
                self.assertEqual(state.stat().st_mode & 0o777, 0o600)
