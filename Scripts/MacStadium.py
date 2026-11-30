#!/usr/bin/env python3
"""Manage ThoughtStream's live sync and hand isolated work to MacStadium."""

import argparse
import json
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import time


SESSION = "thoughtstream-macstadium"
SSH_HOST = "thoughtstream-macstadium"
REMOTE_ROOT = "/Users/administrator/Projects/ThoughtStream-Live"
LOCAL_ROOT = Path(__file__).resolve().parent.parent
SYNC_TIMEOUT = 120
TRANSIENT_STATUSES = {
    "disconnected", "connecting-alpha", "connecting-beta", "watching",
    "scanning", "waiting-for-rescan", "reconciling", "staging-alpha",
    "staging-beta", "transitioning", "saving",
}


class HandoffError(Exception):
    pass


def mutagen_binary():
    binary = shutil.which("mutagen")
    if binary:
        return binary
    fallback = Path("/opt/homebrew/bin/mutagen")
    if fallback.is_file():
        return str(fallback)
    raise HandoffError("Mutagen is not installed. See Scripts/MacStadium.md for setup.")


def run_mutagen(*arguments, capture=False, timeout=30):
    return subprocess.run(
        [mutagen_binary(), "sync", *arguments],
        check=True, text=True, capture_output=capture, timeout=timeout,
    )


def validate_session(sessions):
    if not isinstance(sessions, list) or len(sessions) != 1:
        raise HandoffError("Expected exactly one ThoughtStream sync session; run status.")
    session = sessions[0]
    if not isinstance(session, dict) or session.get("name") != SESSION:
        raise HandoffError("The sync session does not match ThoughtStream.")
    alpha, beta = session.get("alpha", {}), session.get("beta", {})
    if (alpha.get("protocol") != "local"
            or Path(alpha.get("path", "")).resolve() != LOCAL_ROOT
            or beta.get("protocol") != "ssh"
            or beta.get("host") != SSH_HOST
            or beta.get("user") not in (None, "")
            or beta.get("port") not in (None, 0)
            or beta.get("path") != REMOTE_ROOT):
        raise HandoffError("Sync endpoints differ from this checkout and the expected remote workspace.")
    return session


def read_session(timeout=30):
    result = run_mutagen("list", SESSION, "--template", "{{json .}}", capture=True, timeout=timeout)
    try:
        return validate_session(json.loads(result.stdout))
    except (json.JSONDecodeError, TypeError, AttributeError) as error:
        raise HandoffError("Could not read Mutagen's structured session state.") from error


def blocking_sync_problem(session):
    """Problems that waiting or retrying must never conceal."""
    if session.get("paused") is not False:
        return "Sync is paused. Run this script with resume first."
    if session.get("lastError"):
        return "Sync reports an error: " + str(session["lastError"])
    if session.get("conflicts") or session.get("excludedConflicts"):
        return "Sync has conflicting edits. Run status and resolve them before handing off work."
    for name in ("alpha", "beta"):
        endpoint = session.get(name, {})
        for field in ("scanProblems", "excludedScanProblems", "transitionProblems", "excludedTransitionProblems"):
            if endpoint.get(field):
                return name.capitalize() + " has sync problems. Run status for details."
    if session.get("status") not in TRANSIENT_STATUSES:
        return "Sync cannot proceed (status: {}). Run status for details.".format(session.get("status", "unknown"))
    return None


def sync_problem(session):
    blocker = blocking_sync_problem(session)
    if blocker:
        return blocker
    for name in ("alpha", "beta"):
        endpoint = session.get(name, {})
        if endpoint.get("connected") is not True:
            return name.capitalize() + " is disconnected. Check the network and SSH connection."
        if endpoint.get("scanned") is not True:
            return name.capitalize() + " has not completed its first scan."
    if not session.get("successfulCycles"):
        return "Sync has not completed a successful cycle."
    if session.get("status") != "watching":
        return "Sync is not idle (status: {}). Retry after it settles.".format(session.get("status", "unknown"))
    return None


def remaining_time(deadline):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise HandoffError("Sync did not become ready within {} seconds. No remote job was started; check status and SSH connectivity.".format(SYNC_TIMEOUT))
    return remaining


def wait_until_ready(deadline):
    while True:
        session = read_session(timeout=min(30, remaining_time(deadline)))
        blocker = blocking_sync_problem(session)
        if blocker:
            raise HandoffError(blocker)
        if not sync_problem(session):
            return
        time.sleep(min(0.25, remaining_time(deadline)))


def flush():
    deadline = time.monotonic() + SYNC_TIMEOUT
    while True:
        # A daemon can exist before its SSH endpoints have reconnected. Wait for
        # their initial scan before asking Mutagen to complete a fresh cycle.
        wait_until_ready(deadline)
        try:
            run_mutagen("flush", SESSION, capture=True, timeout=remaining_time(deadline))
            break
        except subprocess.CalledProcessError as error:
            # The connection may drop between the state check and flush. This
            # specific availability error is retryable; all other errors fail.
            if "session is not currently able to synchronize" not in (error.stderr or ""):
                raise
            time.sleep(min(0.25, remaining_time(deadline)))
    wait_until_ready(deadline)
    print("ThoughtStream is synced and ready at " + SSH_HOST + ":" + REMOTE_ROOT, flush=True)


def remote_command(arguments, root=REMOTE_ROOT):
    return "cd " + shlex.quote(root) + " && exec " + shlex.join(arguments)


def ssh(arguments, *, interactive=False, script=None):
    command = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15"]
    if interactive:
        command.append("-t")
    command.extend([SSH_HOST, remote_command(arguments)])
    return subprocess.run(command, input=script, text=True).returncode


TEST_SCRIPT = r'''set -euo pipefail
jobs="$1"
test_filter="$2"
source_root="$PWD"
test_root="$(mktemp -d -t thoughtstream-tests)"
printf 'Isolated test directory (retained): %s\n' "$test_root"
mkdir -p "$test_root/Source/Sources" "$test_root/Source/Tests"
rsync -a --exclude .DS_Store "$source_root/Sources/" "$test_root/Source/Sources/"
rsync -a --exclude .DS_Store "$source_root/Tests/" "$test_root/Source/Tests/"
cp "$source_root/Package.swift" "$test_root/Source/Package.swift"
if [ -f "$source_root/Package.resolved" ]; then
    cp "$source_root/Package.resolved" "$test_root/Source/Package.resolved"
fi
args=(test --package-path "$test_root/Source" --scratch-path "$test_root/SwiftBuild" --jobs "$jobs")
if [ -n "$test_filter" ]; then args+=(--filter "$test_filter"); fi
exec swift "${args[@]}"
'''


IOS_BUILD_SCRIPT = r'''set -euo pipefail
configuration="$1"
jobs="$2"
source_root="$PWD"
build_root="$(mktemp -d -t thoughtstream-ios-build)"
printf 'Isolated iOS build directory (retained): %s\n' "$build_root"
mkdir -p "$build_root/iOS"
rsync -a --exclude .DS_Store --exclude build --exclude DerivedData --exclude xcuserdata \
    "$source_root/iOS/" "$build_root/iOS/"
exec xcodebuild -project "$build_root/iOS/ThoughtStream.xcodeproj" \
    -scheme ThoughtStream -configuration "$configuration" \
    -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$build_root/DerivedData" -jobs "$jobs" \
    CODE_SIGNING_ALLOWED=NO build
'''


def positive_integer(value):
    try:
        number = int(value)
    except ValueError:
        raise argparse.ArgumentTypeError("must be a positive integer")
    if number < 1:
        raise argparse.ArgumentTypeError("must be a positive integer")
    return number


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("status", help="Show detailed sync state; exit nonzero if not ready")
    commands.add_parser("flush", help="Wait up to 120 seconds for sync and verify readiness")
    commands.add_parser("pause", help="Pause this sync session")
    commands.add_parser("resume", help="Resume this sync session, then verify readiness")
    commands.add_parser("shell", help="Flush, then open a shell in the remote live workspace")
    build = commands.add_parser("build", help="Flush, then compile an isolated remote snapshot")
    build.add_argument("--configuration", choices=("debug", "release"), default="debug")
    build.add_argument("--jobs", type=positive_integer, default=2)
    ios_build = commands.add_parser("ios-build", help="Flush, then compile an isolated iOS Simulator snapshot")
    ios_build.add_argument("--configuration", choices=("debug", "release"), default="debug")
    ios_build.add_argument("--jobs", type=positive_integer, default=2)
    test = commands.add_parser("test", help="Flush, then run tests in an isolated remote snapshot")
    test.add_argument("--filter", default="", help="Optional Swift test filter")
    test.add_argument("--jobs", type=positive_integer, default=2)
    args = parser.parse_args(argv)
    try:
        if args.command == "status":
            run_mutagen("list", SESSION, "--long")
            problem = sync_problem(read_session())
            if problem:
                raise HandoffError(problem)
        elif args.command == "pause":
            read_session()
            run_mutagen("pause", SESSION)
        else:
            if args.command == "resume":
                read_session()
                run_mutagen("resume", SESSION)
            flush()
            if args.command == "shell":
                return ssh(["/bin/zsh", "-l"], interactive=True)
            if args.command == "build":
                return ssh(["bash", "Scripts/Build-Isolated.sh", "--configuration", args.configuration, "--jobs", str(args.jobs)])
            if args.command == "ios-build":
                return ssh(["bash", "-s", "--", args.configuration.capitalize(), str(args.jobs)], script=IOS_BUILD_SCRIPT)
            if args.command == "test":
                return ssh(["bash", "-s", "--", str(args.jobs), args.filter], script=TEST_SCRIPT)
        return 0
    except subprocess.TimeoutExpired:
        print("MacStadium: sync command timed out. No remote job was started; check status and SSH connectivity.", file=sys.stderr)
    except subprocess.CalledProcessError as error:
        print("MacStadium: sync command failed (exit {}).".format(error.returncode), file=sys.stderr)
        if error.stderr:
            print(error.stderr.strip(), file=sys.stderr)
    except (HandoffError, OSError) as error:
        print("MacStadium: " + str(error), file=sys.stderr)
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
