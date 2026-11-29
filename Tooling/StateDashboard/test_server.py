#!/usr/bin/env python3
"""Unit tests for Tooling/StateDashboard/server.py."""

from __future__ import annotations

import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import threading
import unittest
from urllib.request import urlopen

import server


class ProcessParsingTests(unittest.TestCase):
    def test_parses_gui_children_and_ignores_unrelated(self) -> None:
        lines = [
            "44754 1 120000 Fri Nov 27 11:27:21 2026 /Users/alice/Applications/ThoughtStream WORKING.app/Contents/MacOS/ThoughtStreamWorking",
            "45543 44754 45000 Fri Nov 27 11:27:46 2026 /Users/alice/Applications/ThoughtStream WORKING.app/Contents/Resources/codex/bin/codex app-server",
            "42975 1 30000 Thu Nov 26 09:46:11 2026 /Users/alice/Applications/ThoughtStream.app/Contents/Resources/codex/bin/codex app-server",
            "89961 1 50000 Tue Nov 24 10:09:52 2026 /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node /tmp/worker.js /Users/alice/ThoughtStream",
            "90000 1 10000 Fri Nov 27 11:40:00 2026 python3 /Users/alice/ThoughtStream/Tooling/StateDashboard/server.py --port 43110",
        ]
        procs = server.parse_process_lines(lines, now_ts=1795805000.0)
        self.assertEqual(len(procs), 3)
        grouped = server.group_live_processes(procs, {})
        self.assertEqual(len(grouped["running_apps"]), 1)
        self.assertEqual(grouped["running_apps"][0]["pid"], 44754)
        self.assertEqual(len(grouped["running_apps"][0]["children"]), 1)
        self.assertEqual(grouped["running_apps"][0]["children"][0]["pid"], 45543)
        self.assertEqual(len(grouped["orphans"]), 1)
        self.assertEqual(grouped["orphans"][0]["pid"], 42975)


class BundleDiscoveryTests(unittest.TestCase):
    def _make_fake_app(self, path: Path, *, name: str, bundle_id: str, build: str) -> None:
        macos = path / "Contents" / "MacOS"
        macos.mkdir(parents=True, exist_ok=True)
        (macos / "ThoughtStream").write_bytes(b"fake-binary-" + build.encode())
        with (path / "Contents" / "Info.plist").open("wb") as f:
            plistlib.dump(
                {
                    "CFBundleName": name,
                    "CFBundleDisplayName": name,
                    "CFBundleIdentifier": bundle_id,
                    "CFBundleExecutable": "ThoughtStream",
                    "CFBundleShortVersionString": "0.9.0",
                    "CFBundleVersion": build,
                },
                f,
            )

    def test_discovers_primary_and_hidden_backup_bundles(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            home = Path(tmp) / "home"
            (root / "build").mkdir(parents=True)
            (home / "Applications").mkdir(parents=True)
            cache_build = home / "Library" / "Caches" / "UnfoldNative" / "Build"
            cache_build.mkdir(parents=True)
            (home / "Library" / "Caches" / "UnfoldNative" / "restarts-paused").write_text("")

            working = home / "Applications" / "ThoughtStream WORKING.app"
            backup = home / "Applications" / ".ThoughtStream-previous-20261126.app"
            cached = cache_build / "ThoughtStream.app"
            self._make_fake_app(working, name="ThoughtStream WORKING", bundle_id="app.unfold.native.working", build="30")
            self._make_fake_app(backup, name="ThoughtStream", bundle_id="app.unfold.native", build="29")
            self._make_fake_app(cached, name="ThoughtStream Beta", bundle_id="app.unfold.native", build="30")
            os.symlink(cached, root / "build" / "ThoughtStream.app")

            bundles, artifacts = server.discover_bundles(root, home_dir=home)
            self.assertTrue(artifacts["restarts_paused"])
            by_name = {b["name"]: b for b in bundles if str(home) in b["resolved_path"]}
            self.assertIn("ThoughtStream WORKING.app", by_name)
            self.assertEqual(by_name["ThoughtStream WORKING.app"]["channel"], "working")
            self.assertFalse(by_name["ThoughtStream WORKING.app"]["is_backup"])
            self.assertIn(".ThoughtStream-previous-20261126.app", by_name)
            self.assertTrue(by_name[".ThoughtStream-previous-20261126.app"]["is_backup"])
            self.assertEqual(by_name[".ThoughtStream-previous-20261126.app"]["signed_status"], "unchecked")
            self.assertIn("ThoughtStream.app", by_name)
            self.assertTrue(by_name["ThoughtStream.app"]["symlink_from"].endswith("build/ThoughtStream.app"))


class HttpServerIntegrationTests(unittest.TestCase):
    def test_serves_static_and_api_endpoints(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            subprocess.run(["git", "init", "-b", "main"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=repo, check=True)
            subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, check=True)
            (repo / "Sources").mkdir()
            (repo / "Sources" / "App.swift").write_text("let a = 1" + chr(10))
            subprocess.run(["git", "add", "."], cwd=repo, check=True)
            subprocess.run(["git", "commit", "-m", "Initial"], cwd=repo, check=True, capture_output=True)
            (repo / "Sources" / "App.swift").write_text("let a = 2" + chr(10))
            (repo / "Sources" / "New.swift").write_text("let b = 3" + chr(10))

            handler = server.make_handler(repo_root=repo)
            httpd = server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
            port = httpd.server_address[1]
            thread = threading.Thread(target=httpd.serve_forever, daemon=True)
            thread.start()
            try:
                base = f"http://127.0.0.1:{port}"
                with urlopen(f"{base}/") as r:
                    self.assertEqual(r.status, 200)
                    html = r.read().decode()
                    self.assertIn("ThoughtStream State Radar", html)

                with urlopen(f"{base}/api/state") as r:
                    self.assertEqual(r.status, 200)
                    snap = json.loads(r.read().decode())
                    self.assertEqual(snap["git"]["branch"], "main")
                    new_paths = [f["path"] for f in snap["git"]["real_delta_vs_upstream"]["local_only_new"]]
                    mod_paths = [f["path"] for f in snap["git"]["real_delta_vs_upstream"]["modified"]]
                    self.assertIn("Sources/New.swift", new_paths)
                    self.assertIn("Sources/App.swift", mod_paths)

                with urlopen(f"{base}/api/diff?file=Sources/App.swift&base=HEAD") as r:
                    self.assertEqual(r.status, 200)
                    diff = json.loads(r.read().decode())
                    self.assertEqual(diff["mode"], "diff")
                    self.assertIn("+let a = 2", diff["content"])

                with urlopen(f"{base}/api/diff?file=Sources/New.swift&base=HEAD") as r:
                    self.assertEqual(r.status, 200)
                    diff = json.loads(r.read().decode())
                    self.assertEqual(diff["mode"], "new_file")
                    self.assertIn("+let b = 3", diff["content"])
            finally:
                httpd.shutdown()
                httpd.server_close()


if __name__ == "__main__":
    unittest.main()
