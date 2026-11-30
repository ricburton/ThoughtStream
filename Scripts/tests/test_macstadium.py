#!/usr/bin/env python3
"""Safety checks for the remote handoff gate and SSH command quoting."""

import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

MODULE = Path(__file__).resolve().parents[1] / "MacStadium.py"
SPEC = importlib.util.spec_from_file_location("macstadium", MODULE)
handoff = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(handoff)


class HandoffTests(unittest.TestCase):
    def setUp(self):
        self.session = {
            "name": handoff.SESSION,
            "paused": False,
            "status": "watching",
            "successfulCycles": 1,
            "alpha": {"protocol": "local", "path": str(handoff.LOCAL_ROOT), "connected": True, "scanned": True},
            "beta": {"protocol": "ssh", "host": handoff.SSH_HOST, "path": handoff.REMOTE_ROOT, "connected": True, "scanned": True},
        }

    def test_healthy_session_is_ready(self):
        self.assertIs(handoff.validate_session([self.session]), self.session)
        self.assertIsNone(handoff.sync_problem(self.session))

    def test_incomplete_or_wrong_session_cannot_be_used(self):
        for sessions in ([], [self.session, self.session], [{}]):
            with self.subTest(sessions=sessions), self.assertRaises(handoff.HandoffError):
                handoff.validate_session(sessions)
        for side, key, value in (("alpha", "path", "/tmp/other"), ("beta", "host", "other-host"), ("beta", "path", "/tmp/other"), ("beta", "user", "other-user"), ("beta", "port", 2222)):
            session = copy.deepcopy(self.session)
            session[side][key] = value
            with self.subTest(side=side, key=key), self.assertRaises(handoff.HandoffError):
                handoff.validate_session([session])

    def test_conflicts_errors_and_unsettled_state_block_handoff(self):
        for key, value in (("paused", True), ("lastError", "offline"), ("conflicts", [{"root": "file"}]), ("excludedConflicts", 1), ("successfulCycles", 0), ("status", "halted-on-root-deletion"), ("status", "staging-beta")):
            session = copy.deepcopy(self.session)
            session[key] = value
            with self.subTest(key=key, value=value):
                self.assertIsNotNone(handoff.sync_problem(session))
        for side in ("alpha", "beta"):
            for key, value in (("connected", False), ("scanned", False), ("scanProblems", ["error"]), ("excludedScanProblems", 1), ("transitionProblems", ["error"]), ("excludedTransitionProblems", 1)):
                session = copy.deepcopy(self.session)
                session[side][key] = value
                with self.subTest(side=side, key=key):
                    self.assertIsNotNone(handoff.sync_problem(session))

    def test_remote_command_preserves_arguments_and_directory(self):
        with tempfile.TemporaryDirectory(prefix="thoughtstream quote '") as root:
            arguments = ["space here", "quote'\"", "$(touch should-not-exist)", "`touch should-not-exist`", "line\nbreak"]
            script = "import json,os,sys; print(json.dumps([os.getcwd(), sys.argv[1:]]))"
            command = handoff.remote_command([sys.executable, "-c", script, *arguments], root=root)
            result = subprocess.run(["/bin/sh", "-c", command], text=True, capture_output=True, check=True)
            directory, received = json.loads(result.stdout)
            self.assertEqual(Path(directory).resolve(), Path(root).resolve())
            self.assertEqual(received, arguments)
            self.assertFalse((Path(root) / "should-not-exist").exists())

    def test_test_snapshot_script_has_valid_shell_syntax(self):
        subprocess.run(["/bin/bash", "-n"], input=handoff.TEST_SCRIPT, text=True, check=True)

    def test_ios_build_snapshot_script_has_valid_shell_syntax(self):
        subprocess.run(["/bin/bash", "-n"], input=handoff.IOS_BUILD_SCRIPT, text=True, check=True)

    def test_flush_waits_for_reconnection_and_first_scan(self):
        connecting = copy.deepcopy(self.session)
        connecting.update(status="connecting-beta", successfulCycles=0)
        connecting["beta"].update(connected=False, scanned=False)
        scanning = copy.deepcopy(self.session)
        scanning.update(status="scanning", successfulCycles=0)
        scanning["beta"]["scanned"] = False
        with mock.patch.object(handoff, "read_session", side_effect=[connecting, scanning, self.session, self.session]) as read, mock.patch.object(handoff, "run_mutagen") as run, mock.patch.object(handoff.time, "sleep"), mock.patch("builtins.print"):
            run.side_effect = lambda *args, **kwargs: self.assertEqual(read.call_count, 3)
            handoff.flush()
            self.assertEqual(run.call_count, 1)
            self.assertEqual(run.call_args.args, ("flush", handoff.SESSION))

    def test_flush_never_waits_through_blocking_problems(self):
        problems = [
            {"paused": True}, {"conflicts": ["file"]},
            {"status": "halted-on-root-deletion"}, {"lastError": "scan failed"},
            {"alpha": {"connected": False, "scanProblems": ["denied"]}},
            {"beta": {"connected": False, "transitionProblems": ["denied"]}},
        ]
        for problem in problems:
            session = copy.deepcopy(self.session)
            session.update(problem)
            with self.subTest(problem=problem), mock.patch.object(handoff, "read_session", return_value=session), mock.patch.object(handoff, "run_mutagen") as run, mock.patch.object(handoff.time, "sleep") as sleep:
                with self.assertRaises(handoff.HandoffError):
                    handoff.flush()
                run.assert_not_called()
                sleep.assert_not_called()

    def test_flush_retries_only_explicit_availability_race(self):
        unavailable = subprocess.CalledProcessError(1, "mutagen", stderr="session is not currently able to synchronize")
        with mock.patch.object(handoff, "read_session", return_value=self.session), mock.patch.object(handoff, "run_mutagen", side_effect=[unavailable, None]) as run, mock.patch.object(handoff.time, "sleep"), mock.patch("builtins.print"):
            handoff.flush()
            self.assertEqual(run.call_count, 2)
        failed = subprocess.CalledProcessError(1, "mutagen", stderr="permission denied")
        with mock.patch.object(handoff, "read_session", return_value=self.session), mock.patch.object(handoff, "run_mutagen", side_effect=failed) as run, mock.patch.object(handoff.time, "sleep") as sleep:
            with self.assertRaises(subprocess.CalledProcessError):
                handoff.flush()
            self.assertEqual(run.call_count, 1)
            sleep.assert_not_called()

    def test_reconnection_wait_has_one_bounded_deadline(self):
        connecting = copy.deepcopy(self.session)
        connecting["status"] = "connecting-beta"
        connecting["beta"]["connected"] = False
        clock = [0.0]
        def advance(seconds):
            clock[0] += seconds
        with mock.patch.object(handoff, "SYNC_TIMEOUT", 0.5), mock.patch.object(handoff, "read_session", return_value=connecting), mock.patch.object(handoff, "run_mutagen") as run, mock.patch.object(handoff.time, "monotonic", side_effect=lambda: clock[0]), mock.patch.object(handoff.time, "sleep", side_effect=advance):
            with self.assertRaisesRegex(handoff.HandoffError, "within 0.5 seconds"):
                handoff.flush()
            run.assert_not_called()
            self.assertEqual(clock[0], 0.5)


if __name__ == "__main__":
    unittest.main()
