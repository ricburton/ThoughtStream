#!/usr/bin/env python3
"""Install the trusted PR watcher as a per-user macOS LaunchAgent."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import time


LABEL = "com.thoughtstream.pr-watcher"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path.home() / "ThoughtStreamCI")
    parser.add_argument("--tart", type=Path)
    parser.add_argument("--base-vm", default="thoughtstream-ci-xcode-base")
    parser.add_argument("--start", action="store_true", help="Start or reload only the PR watcher")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("The LaunchAgent installer requires macOS")
    root = args.root.expanduser().resolve()
    tart = (args.tart or root / "tools/tart.app/Contents/MacOS/tart").expanduser().resolve()
    if not tart.is_file() or not os.access(str(tart), os.X_OK):
        parser.error("Install Tart first and pass its executable with --tart")
    source = Path(__file__).with_name("pr_watcher.py")
    if not source.is_file():
        parser.error("pr_watcher.py must be beside this installer")
    for directory in (root, root / "bin", root / "logs"):
        directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    config_path = root / "config.json"
    config = json.loads(config_path.read_text()) if config_path.exists() else {}
    config.update({"repo": "ricburton/ThoughtStream", "tart_path": str(tart), "base_vm": args.base_vm})
    config.setdefault("poll_interval_seconds", 300)
    config.setdefault("job_timeout_seconds", 3600)
    config_path.write_text(json.dumps(config, indent=2) + "\n")
    config_path.chmod(0o600)
    destination = root / "bin/pr_watcher.py"
    if source.resolve() != destination:
        temporary = destination.with_suffix(".tmp")
        shutil.copyfile(str(source), str(temporary))
        temporary.chmod(0o700)
        temporary.replace(destination)
    agents = Path.home() / "Library/LaunchAgents"
    agents.mkdir(parents=True, exist_ok=True)
    plist_path = agents / (LABEL + ".plist")
    plist = {
        "Label": LABEL,
        "ProgramArguments": [sys.executable, "-u", str(destination), "--root", str(root), "watch"],
        "WorkingDirectory": str(root),
        "RunAtLoad": True,
        "KeepAlive": True,
        "ThrottleInterval": 30,
        "ExitTimeOut": 180,
        "ProcessType": "Background",
        "Nice": 10,
        "StandardOutPath": str(root / "logs/agent.stdout.log"),
        "StandardErrorPath": str(root / "logs/agent.stderr.log"),
        "EnvironmentVariables": {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "PYTHONUNBUFFERED": "1"},
    }
    with plist_path.open("wb") as stream:
        plistlib.dump(plist, stream)
    plist_path.chmod(0o600)
    # Preserve the development no-restart policy on the remote Mac as well.
    pause = Path.home() / "Library/Caches/UnfoldNative/restarts-paused"
    pause.parent.mkdir(parents=True, exist_ok=True)
    pause.touch(exist_ok=True)
    if args.start:
        target = "gui/{}/{}".format(os.getuid(), LABEL)
        subprocess.run(["launchctl", "bootout", target], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.monotonic() + 200
        while subprocess.run(["launchctl", "print", target], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
            if time.monotonic() >= deadline:
                raise RuntimeError("The previous watcher is still stopping; no second watcher was started")
            time.sleep(0.5)
        subprocess.run(["launchctl", "bootstrap", "gui/{}".format(os.getuid()), str(plist_path)], check=True)
        subprocess.run(["launchctl", "print", target], check=True)
    print("Installed watcher: {}".format(destination))
    print("LaunchAgent: {}".format(plist_path))
    print("Configuration: {}".format(config_path))


if __name__ == "__main__":
    main()
