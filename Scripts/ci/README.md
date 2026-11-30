# Remote Mac pull request tests

`pr_watcher.py` polls public GitHub pull requests and tests each observed head and
target-branch revision in a new macOS Tart VM. It needs Python 3.9 or later and
uses only the standard library. The installed controller is a trusted copy
outside the repository; pull requests cannot update it.

The watcher polls every five minutes, including while a build is running. It
queues existing open pull requests at startup and subsequent changes to either
the head or base SHA. SQLite records completed revisions, pending jobs, and
bounded retries across restarts. One VM runs at a time. Revisions that appear and
disappear entirely between polls cannot be discovered.

Inside each disposable VM it fetches and verifies both exact revisions, merges
the contribution into its target revision, prepares the pinned source tools,
runs the Swift tests, and builds the release executable. A failed test suite does
not suppress the release compilation. Passing requires a successful test
command, verified nonzero test counts with no failures, and a successful release
build. Counts come from the XML report or XCTest's complete run summary when
the toolchain does not emit XML for serial XCTest. Logs distinguish merge,
preparation, test, build, and infrastructure failures.

The VM is stopped and deleted after the run. No host directory, clipboard,
audio, USB accessory, GitHub token, or personal account is attached. Networking
uses Tart's standard NAT. The watcher does not install or launch the ThoughtStream
app, use signed-in model accounts, merge pull requests, or publish GitHub comments
or checks. Results are retained locally on the Mac; the repository's existing
GitHub-hosted workflow remains independent.

## Install on the test Mac

Install [Tart](https://tart.run/quick-start/) and clone a trusted macOS image with
full Xcode, Python, and the Tart guest agent. Command Line Tools alone do not
include XCTest; the watcher checks for the XCTest runner before building.
The reference setup uses Tart 2.42.0 and a local template named
`thoughtstream-ci-xcode-base`. On the remote Mac, this template was built from
the Tahoe base image with a verified copy of the Mac's Xcode 27.2 installation;
an XCTest probe passed inside the template before use. No host shares are
attached to PR jobs. Alternatively, the prebuilt full-Xcode image below provides
the required tools. The watcher only clones the local template and does not
automatically refresh it.

```sh
mkdir -p ~/ThoughtStreamCI/tools
# Install Tart here, preserving its signed .app bundle.
~/ThoughtStreamCI/tools/tart.app/Contents/MacOS/tart clone \
  ghcr.io/cirruslabs/macos-tahoe-xcode:latest thoughtstream-ci-xcode-base
```

Copy this directory's Python files to a trusted staging directory on the test
Mac, then run:

```sh
/usr/bin/python3 install_pr_watcher.py --root ~/ThoughtStreamCI --start
```

The installer writes `~/ThoughtStreamCI/bin/pr_watcher.py`, `config.json`, and
`~/Library/LaunchAgents/com.thoughtstream.pr-watcher.plist`. It preserves the
development restart-pause marker. The LaunchAgent runs while that macOS user is
logged in, restarts the watcher if it exits, and starts at subsequent logins.
No administrator privileges are needed. Use a logged-in GUI session so the VM
and AppKit tests have their expected environment.

Default configuration:

```json
{
  "repo": "ricburton/ThoughtStream",
  "tart_path": "/Users/administrator/ThoughtStreamCI/tools/tart.app/Contents/MacOS/tart",
  "base_vm": "thoughtstream-ci-xcode-base",
  "poll_interval_seconds": 300,
  "job_timeout_seconds": 3600
}
```

The five-minute interval stays within the public API's anonymous request budget
for ordinary repository activity. GitHub rate-limit responses postpone polling.
The Mac needs network access to GitHub and the build dependency hosts.

## Inspect or stop

```sh
/usr/bin/python3 ~/ThoughtStreamCI/bin/pr_watcher.py --root ~/ThoughtStreamCI status
launchctl print gui/$(id -u)/com.thoughtstream.pr-watcher
launchctl bootout gui/$(id -u)/com.thoughtstream.pr-watcher
```

`status.json`, `state.sqlite3`, and `logs/` live under `~/ThoughtStreamCI`.
The SQLite database is the authoritative queue. Per-job logs and results identify
the head/base pair and each stage's outcome. To start again:

```sh
launchctl bootstrap gui/$(id -u) \
  ~/Library/LaunchAgents/com.thoughtstream.pr-watcher.plist
```

Queue a known main-branch revision as a baseline through the same VM execution
path (replace the placeholder with its complete 40-character commit SHA):

```sh
/usr/bin/python3 ~/ThoughtStreamCI/bin/pr_watcher.py --root ~/ThoughtStreamCI \
  enqueue-baseline --sha COMMIT_SHA
```

Update the installed controller only from reviewed source, then rerun the
installer with `--start`. Changing source files in a contribution never changes
the installed watcher. To test the controller itself without GitHub or a VM:

```sh
python3 -m unittest discover -s Scripts/ci -p 'test_*.py'
```
