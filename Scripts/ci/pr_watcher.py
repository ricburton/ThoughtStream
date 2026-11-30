#!/usr/bin/env python3
"""Poll public PRs and test exact head/base pairs in disposable Tart VMs.

Only this trusted controller executes on the host. No repository checkout,
credential, shared directory, or GitHub write access is used on the host.
Python 3.9+; all dependencies are from the standard library.
"""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import sqlite3
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET


DEFAULTS = {
    "repository": "ricburton/ThoughtStream",
    "tart": "/Users/administrator/ThoughtStreamCI/tools/tart.app/Contents/MacOS/tart",
    "template": "thoughtstream-ci-xcode-base",
    "poll_seconds": 300,
    "max_attempts": 3,
    "retry_seconds": 300,
    "boot_timeout": 240,
    "setup_timeout": 600,
    "prepare_timeout": 600,
    "test_timeout": 1200,
    "build_timeout": 1200,
    "job_timeout": 3600,
    "log_limit_bytes": 64 * 1024 * 1024,
    "log_retention_days": 30,
}
SHA = re.compile(r"[0-9a-f]{40}\Z")
REPOSITORY = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\Z")
VM_NAME = re.compile(r"tsci-[0-9a-f]{20}-[1-9][0-9]*\Z")
GUEST_ROOT = "/tmp/thoughtstream-ci"
SAFE_GUEST_ENV = ["/usr/bin/env", "-i", "PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
                  "LANG=en_US.UTF-8", "CI=true", "GIT_TERMINAL_PROMPT=0"]

# Numbers, SHAs and repository are positional arguments, never shell source.
SETUP_SCRIPT = r'''set -eu
repository="$1"; pr="$2"; head="$3"; base="$4"
/usr/bin/sw_vers
/usr/bin/uname -m
/usr/bin/swift --version
/usr/bin/id
xcrun --find xctest >/dev/null 2>&1 || { echo 'Full Xcode is required: XCTest runner is missing' >&2; exit 46; }
mkdir -p /tmp/thoughtstream-ci/repo
cd /tmp/thoughtstream-ci/repo
git init -q
git config user.name 'ThoughtStream CI'
git config user.email 'thoughtstream-ci@localhost'
git config core.hooksPath /dev/null
git remote add origin "https://github.com/$repository.git"
if [ "$pr" != 0 ]; then
    git fetch --no-tags origin "refs/pull/$pr/head"
    if [ "$(git rev-parse FETCH_HEAD)" != "$head" ]; then
        git fetch --no-tags origin "$head" || exit 44
    fi
else
    git fetch --no-tags origin "$head"
fi
[ "$(git rev-parse FETCH_HEAD)" = "$head" ] || exit 45
git update-ref refs/heads/ci-head "$head"
git fetch --no-tags origin "$base"
[ "$(git rev-parse FETCH_HEAD)" = "$base" ] || exit 45
git checkout --detach "$base"
if [ "$head" != "$base" ]; then
    git merge --no-edit --no-ff "$head" || exit 43
fi
git merge-base --is-ancestor "$head" HEAD
git merge-base --is-ancestor "$base" HEAD
git rev-parse HEAD > /tmp/thoughtstream-ci/integration-sha
'''

# A guest-side watchdog kills the complete Swift process group on timeout, so
# release compilation can still run after a failed or timed-out test suite.
STAGE_SCRIPT = r'''set -eu
exec /usr/bin/python3 - "$1" "$2" <<'PY'
import os, signal, subprocess, sys
stage, timeout = sys.argv[1], int(sys.argv[2])
root = '/tmp/thoughtstream-ci'
commands = {
    'prepare': ['/usr/bin/python3', 'Scripts/Prepare-Source-Build.py'],
    'test': ['/usr/bin/swift', 'test', '--scratch-path', root + '/build', '--jobs', '2',
             '--xunit-output', root + '/results.xml'],
    'build': ['/usr/bin/swift', 'build', '--scratch-path', root + '/build',
              '--configuration', 'release', '--jobs', '2'],
}
process = subprocess.Popen(commands[stage], cwd=root + '/repo', start_new_session=True)
try:
    code = process.wait(timeout=timeout)
except subprocess.TimeoutExpired:
    os.killpg(process.pid, signal.SIGTERM)
    try:
        process.wait(timeout=10)
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        process.wait()
    code = 124
sys.exit(code if code >= 0 else 128 - code)
PY
'''


def valid_revision(value):
    if not isinstance(value, str) or not SHA.fullmatch(value):
        raise ValueError("Expected a complete lowercase Git SHA")
    return value


def validate_pair(number, head, base):
    if type(number) is not int or number < 0:
        raise ValueError("Invalid pull request number")
    return number, valid_revision(head), valid_revision(base)


def load_config(root):
    config = dict(DEFAULTS)
    path = root / "config.json"
    if path.exists():
        config.update(json.loads(path.read_text()))
    for external, internal in {"repo": "repository", "tart_path": "tart", "base_vm": "template",
                               "poll_interval_seconds": "poll_seconds", "job_timeout_seconds": "job_timeout"}.items():
        if external in config:
            config[internal] = config[external]
    if not REPOSITORY.fullmatch(config["repository"]):
        raise ValueError("Invalid repository")
    if not Path(config["tart"]).is_absolute():
        raise ValueError("Tart path must be absolute")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", config["template"]):
        raise ValueError("Template must be a local VM name")
    for key, value in DEFAULTS.items():
        if isinstance(value, int) and (type(config[key]) is not int or config[key] <= 0):
            raise ValueError("Invalid configuration value: " + key)
    config["poll_seconds"] = max(120, config["poll_seconds"])
    return config


def atomic_json(path, value):
    temporary = path.with_name(path.name + "." + str(threading.get_ident()) + ".tmp")
    with temporary.open("w") as stream:
        json.dump(value, stream, indent=2, sort_keys=True)
        stream.write("\n")
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(str(temporary), str(path))


class Store:
    def __init__(self, root):
        self.root = Path(root)
        self.root.mkdir(parents=True, exist_ok=True)
        self.path = self.root / "state.sqlite3"
        with self.connect() as connection:
            connection.executescript('''
                PRAGMA journal_mode=WAL;
                CREATE TABLE IF NOT EXISTS jobs (
                    id TEXT PRIMARY KEY, pr_number INTEGER NOT NULL,
                    head_sha TEXT NOT NULL, base_sha TEXT NOT NULL,
                    status TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL, updated_at REAL NOT NULL,
                    next_attempt REAL NOT NULL DEFAULT 0, vm_name TEXT,
                    result TEXT, error TEXT,
                    UNIQUE(pr_number, head_sha, base_sha));
                CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            ''')

    @contextlib.contextmanager
    def connect(self):
        connection = sqlite3.connect(str(self.path), timeout=30)
        connection.row_factory = sqlite3.Row
        try:
            with connection:
                yield connection
        finally:
            connection.close()

    def enqueue(self, number, head, base):
        number, head, base = validate_pair(number, head, base)
        identifier = hashlib.sha256((str(number) + ":" + head + ":" + base).encode()).hexdigest()[:20]
        now = time.time()
        with self.connect() as connection:
            cursor = connection.execute(
                "INSERT OR IGNORE INTO jobs (id,pr_number,head_sha,base_sha,status,created_at,updated_at) VALUES (?,?,?,?,?,?,?)",
                (identifier, number, head, base, "queued", now, now))
        return identifier, cursor.rowcount == 1

    def claim(self):
        now = time.time()
        with self.connect() as connection:
            connection.execute("BEGIN IMMEDIATE")
            row = connection.execute(
                "SELECT * FROM jobs WHERE status IN ('queued','retry_wait') AND next_attempt<=? ORDER BY created_at,id LIMIT 1", (now,)).fetchone()
            if row is None:
                return None
            attempts = row["attempts"] + 1
            vm_name = "tsci-" + row["id"] + "-" + str(attempts)
            connection.execute("UPDATE jobs SET status='running',attempts=?,vm_name=?,updated_at=? WHERE id=?",
                               (attempts, vm_name, now, row["id"]))
            return dict(connection.execute("SELECT * FROM jobs WHERE id=?", (row["id"],)).fetchone())

    def finish(self, job, result, config):
        status = result["status"]
        retry = result.get("retryable", False) and job["attempts"] < config["max_attempts"]
        if retry:
            status = "retry_wait"
        with self.connect() as connection:
            connection.execute("UPDATE jobs SET status=?,result=?,error=?,updated_at=?,next_attempt=? WHERE id=?",
                               (status, json.dumps(result), result.get("error"), time.time(),
                                time.time() + config["retry_seconds"] * (2 ** (job["attempts"] - 1)) if retry else 0,
                                job["id"]))

    def running(self):
        with self.connect() as connection:
            return [dict(row) for row in connection.execute("SELECT * FROM jobs WHERE status IN ('running','cleanup_failed')")]

    def set_meta(self, key, value):
        with self.connect() as connection:
            connection.execute("INSERT OR REPLACE INTO metadata VALUES (?,?)", (key, json.dumps(value)))

    def get_meta(self, key, default=None):
        with self.connect() as connection:
            row = connection.execute("SELECT value FROM metadata WHERE key=?", (key,)).fetchone()
            return json.loads(row[0]) if row else default

    def snapshot(self):
        with self.connect() as connection:
            counts = dict(connection.execute("SELECT status,count(*) FROM jobs GROUP BY status").fetchall())
            jobs = [dict(row) for row in connection.execute("SELECT * FROM jobs ORDER BY updated_at DESC LIMIT 30")]
            metadata = {row["key"]: json.loads(row["value"]) for row in connection.execute("SELECT * FROM metadata")}
        for job in jobs:
            if job["result"]:
                job["result"] = json.loads(job["result"])
        return {"counts": counts, "jobs": jobs, "metadata": metadata, "generated_at": time.time()}

    def publish(self):
        atomic_json(self.root / "status.json", self.snapshot())


class RateLimited(Exception):
    def __init__(self, delay):
        self.delay = delay
        super().__init__("GitHub requested a polling delay of " + str(delay) + " seconds")


def rate_delay(headers, now=None):
    now = time.time() if now is None else now
    delays = [60]
    try:
        delays.append(float(headers.get("Retry-After", "0")))
    except ValueError:
        pass
    if headers.get("X-RateLimit-Remaining") == "0":
        try:
            delays.append(float(headers.get("X-RateLimit-Reset", "0")) - now + 5)
        except ValueError:
            pass
    return max(delays)


class Poller:
    def __init__(self, store, config, opener=urllib.request.urlopen):
        self.store, self.config, self.opener = store, config, opener

    def poll(self):
        url = "https://api.github.com/repos/" + self.config["repository"] + "/pulls?state=open&per_page=100"
        pages, observed, added = 0, 0, 0
        delay = self.config["poll_seconds"]
        while url:
            request = urllib.request.Request(url, headers={"Accept": "application/vnd.github+json", "User-Agent": "ThoughtStream-PR-Watcher/1"})
            try:
                with self.opener(request, timeout=30) as response:
                    body = response.read(8 * 1024 * 1024 + 1)
                    headers = response.headers
            except urllib.error.HTTPError as error:
                if error.code in (403, 429):
                    delay = rate_delay(error.headers)
                    error.close()
                    raise RateLimited(delay) from error
                error.close()
                raise
            if len(body) > 8 * 1024 * 1024:
                raise ValueError("GitHub response exceeded size limit")
            pulls = json.loads(body)
            if not isinstance(pulls, list):
                raise ValueError("GitHub pull response was not an array")
            for pull in pulls:
                number, head, base = validate_pair(pull["number"], pull["head"]["sha"], pull["base"]["sha"])
                if number == 0:
                    raise ValueError("Invalid GitHub pull request number")
                _, inserted = self.store.enqueue(number, head, base)
                observed += 1
                added += int(inserted)
            pages += 1
            try:
                delay = max(delay, int(headers.get("X-Poll-Interval", "0")))
            except ValueError:
                pass
            if headers.get("X-RateLimit-Remaining") == "0":
                delay = max(delay, rate_delay(headers))
            next_url = None
            for link in headers.get("Link", "").split(","):
                match = re.match(r'\s*<([^>]+)>;\s*rel="next"', link)
                if match:
                    next_url = match.group(1)
            if next_url and not next_url.startswith("https://api.github.com/repos/" + self.config["repository"] + "/pulls?"):
                raise ValueError("Unexpected GitHub pagination URL")
            if next_url and (pages >= 20 or headers.get("X-RateLimit-Remaining") == "0"):
                raise RateLimited(delay)
            url = next_url
        # Budget at most 30 requests/hour for this watcher, leaving shared-IP headroom.
        delay = max(delay, pages * 120)
        self.store.set_meta("poll", {"last_success": time.time(), "observed": observed, "added": added, "pages": pages, "next_delay": delay})
        self.store.set_meta("poll_error", None)
        return delay


def terminate_process(process):
    if process.poll() is not None:
        return
    with contextlib.suppress(ProcessLookupError):
        os.killpg(process.pid, signal.SIGTERM)
    try:
        process.wait(timeout=10)
    except subprocess.TimeoutExpired:
        with contextlib.suppress(ProcessLookupError):
            os.killpg(process.pid, signal.SIGKILL)
        process.wait(timeout=10)


def run_logged(argv, log_path, timeout, input_text=None, limit=64 * 1024 * 1024, stop=None):
    """Drain output without unbounded RAM/disk; kill host process group on timeout."""
    log_path.parent.mkdir(parents=True, exist_ok=True)
    process = subprocess.Popen(argv, stdin=subprocess.PIPE if input_text is not None else subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
    truncated = [False]
    def drain():
        count = 0
        with log_path.open("wb") as output:
            while True:
                chunk = process.stdout.read1(65536)
                if not chunk:
                    break
                remaining = max(0, limit - count)
                output.write(chunk[:remaining])
                output.flush()
                count += len(chunk)
                truncated[0] = truncated[0] or count > limit
            if truncated[0]:
                output.write(b"\n[CI output truncated]\n")
        process.stdout.close()
    reader = threading.Thread(target=drain, daemon=True)
    reader.start()
    timed_out = False
    interrupted = False
    try:
        if input_text is not None:
            with contextlib.suppress(BrokenPipeError):
                process.stdin.write(input_text.encode())
            with contextlib.suppress(BrokenPipeError):
                process.stdin.close()
        deadline = time.monotonic() + timeout
        while process.poll() is None:
            if stop is not None and stop.is_set():
                interrupted = True
                break
            if time.monotonic() >= deadline:
                timed_out = True
                break
            time.sleep(0.1)
    finally:
        if process.poll() is None:
            terminate_process(process)
        reader.join(timeout=15)
    if reader.is_alive():
        raise RuntimeError("Command output pipe did not close")
    return {"returncode": process.returncode, "timed_out": timed_out, "interrupted": interrupted,
            "truncated": truncated[0], "log": str(log_path)}


def parse_test_report(data):
    if len(data) > 8 * 1024 * 1024 or b"<!DOCTYPE" in data.upper() or b"<!ENTITY" in data.upper():
        raise ValueError("Unsafe or oversized test report")
    root = ET.fromstring(data)
    cases = list(root.iter("testcase"))
    skipped = sum(case.find("skipped") is not None for case in cases)
    failures = sum(case.find("failure") is not None for case in cases)
    errors = sum(case.find("error") is not None for case in cases)
    if len(cases) - skipped <= 0:
        raise ValueError("Test report contains no executed tests")
    return {"total": len(cases), "executed": len(cases) - skipped, "skipped": skipped, "failures": failures, "errors": errors}


def parse_xctest_log(data):
    """Validate a complete serial XCTest run when SwiftPM emits no XML."""
    if len(data) > 64 * 1024 * 1024 or b"[CI output truncated]" in data:
        raise ValueError("XCTest output was truncated")
    text = data.decode("utf-8", errors="replace")
    starts = list(re.finditer(r"^Test Suite 'All tests' started at [^\r\n]+\r?$", text, re.M))
    summaries = list(re.finditer(
        r"^Test Suite 'All tests' (passed|failed) at [^\r\n]+\r?\n"
        r"[ \t]+Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?"
        r"(\d+) failures? \((\d+) unexpected\) in [^\r\n]+", text, re.M))
    if len(starts) != 1 or len(summaries) != 1 or starts[0].end() >= summaries[0].start():
        raise ValueError("Missing or ambiguous complete XCTest run")
    summary = summaries[0]
    state, total, skipped, reported, unexpected = summary.groups()
    total, skipped, reported, unexpected = int(total), int(skipped or 0), int(reported), int(unexpected)
    pattern = r"^Test Case '([^'\r\n]+)' (passed|failed|skipped) \([^\r\n]+\)\.\r?$"
    cases = re.findall(pattern, text[starts[0].end():summary.start()], re.M)
    if len(cases) != total or len(re.findall(pattern, text, re.M)) != total or len({name for name, _ in cases}) != total:
        raise ValueError("XCTest case records do not match the completed summary")
    failed = [name for name, result in cases if result == "failed"]
    if sum(result == "skipped" for _, result in cases) != skipped or total - skipped <= 0:
        raise ValueError("XCTest report contains no executed tests or inconsistent skips")
    if unexpected > reported or reported < len(failed) or bool(reported) != bool(failed):
        raise ValueError("XCTest failure counts are inconsistent")
    if (state == "passed") != (reported == 0):
        raise ValueError("XCTest completion state contradicts its failure counts")
    return {"total": total, "executed": total - skipped, "skipped": skipped,
            "passed": total - skipped - len(failed), "failures": len(failed),
            "errors": unexpected, "reported_failures": reported, "failed_tests": failed}


class Runner:
    def __init__(self, root, config, store=None, stop=None):
        self.root, self.config, self.store = Path(root), config, store
        self.stop = stop or threading.Event()
        self.vm_process = None
        self.vm_log = None

    def command(self, args, log, timeout, script=None, limit=None, cleanup=False):
        return run_logged([self.config["tart"]] + args, log, timeout, script,
                          self.config["log_limit_bytes"] if limit is None else limit,
                          None if cleanup else self.stop)

    @staticmethod
    def require(result, message):
        if result["returncode"] != 0 or result["timed_out"] or result["interrupted"]:
            raise RuntimeError(message + ": " + json.dumps(result))

    def stage(self, name, job, directory, deadline):
        if self.store:
            self.store.set_meta("current", {"job": job["id"], "stage": name, "since": time.time()})
            self.store.publish()
        timeout = min(self.config[name + "_timeout"], max(1, int(deadline - time.monotonic()) - 30))
        if time.monotonic() >= deadline:
            raise RuntimeError("Total job deadline exceeded")
        return self.command(["exec", "-i", job["vm_name"]] + SAFE_GUEST_ENV + ["/bin/bash", "-s", "--", name, str(timeout)],
                            directory / (name + ".log"), timeout + 30, STAGE_SCRIPT)

    def pipeline(self, job, directory, deadline):
        prepared = self.stage("prepare", job, directory, deadline)
        if prepared["timed_out"] or prepared["interrupted"]:
            raise RuntimeError("Preparation transport interrupted")
        if prepared["returncode"] != 0:
            return {"status": "preparation_failed", "retryable": False, "prepare": prepared,
                    "log_directory": str(directory)}
        tests = self.stage("test", job, directory, deadline)
        # A host-side transport timeout means the guest watchdog could not be
        # confirmed. Abort and destroy the VM instead of leaving Swift running.
        if tests["timed_out"] or tests["interrupted"]:
            raise RuntimeError("Test transport interrupted")
        report_result = self.command(["exec", job["vm_name"], "/bin/cat", GUEST_ROOT + "/results.xml"],
                                     directory / "results.xml", 30, limit=8 * 1024 * 1024)
        counts, report_error, evidence_source = None, None, None
        try:
            self.require(report_result, "Missing test report")
            if report_result["truncated"]:
                raise ValueError("Test report exceeded size limit")
            counts = parse_test_report((directory / "results.xml").read_bytes())
            evidence_source = "xunit"
        except (RuntimeError, ValueError, OSError, ET.ParseError) as error:
            report_error = str(error)
            try:
                if tests["truncated"]:
                    raise ValueError("XCTest output was truncated")
                counts = parse_xctest_log((directory / "test.log").read_bytes())
                evidence_source, report_error = "xctest_log", None
            except (ValueError, OSError) as fallback_error:
                report_error += "; XCTest fallback: " + str(fallback_error)
        if tests["truncated"]:
            counts, evidence_source = None, None
            report_error = "Test output exceeded its size limit"
        # Always compile the release after an ordinary test failure/guest timeout.
        build = self.stage("build", job, directory, deadline)
        if build["timed_out"] or build["interrupted"]:
            raise RuntimeError("Build transport interrupted")
        test_ok = tests["returncode"] == 0 and counts is not None and counts["failures"] == 0 and counts["errors"] == 0
        build_ok = build["returncode"] == 0
        status = "passed" if test_ok and build_ok else ("test_and_build_failed" if not test_ok and not build_ok else "test_failed" if not test_ok else "build_failed")
        return {"status": status, "retryable": False, "tests": tests, "test_counts": counts,
                "test_report_error": report_error, "test_evidence_source": evidence_source,
                "prepare": prepared, "build": build, "log_directory": str(directory)}

    def cleanup(self, vm_name, directory):
        if not VM_NAME.fullmatch(vm_name):
            raise ValueError("Refusing to clean an unrecognized VM name")
        self.command(["stop", vm_name], directory / "stop.log", 45, cleanup=True)
        if self.vm_process is not None:
            terminate_process(self.vm_process)
            self.vm_process = None
        if self.vm_log is not None:
            self.vm_log.close()
            self.vm_log = None
        deleted = self.command(["delete", vm_name], directory / "delete.log", 60, cleanup=True)
        if deleted["returncode"] != 0:
            listed = self.command(["list", "--source", "local", "--format", "json"], directory / "cleanup-list.json", 30, cleanup=True)
            self.require(listed, "Could not verify VM cleanup")
            names = {item["Name"] for item in json.loads((directory / "cleanup-list.json").read_text())}
            if vm_name in names:
                raise RuntimeError("VM cleanup failed: " + vm_name)

    def execute(self, job):
        validate_pair(job["pr_number"], job["head_sha"], job["base_sha"])
        if not VM_NAME.fullmatch(job["vm_name"]):
            raise ValueError("Invalid job VM name")
        directory = self.root / "logs" / job["id"] / str(job["attempts"])
        directory.mkdir(parents=True, exist_ok=True)
        deadline = time.monotonic() + self.config["job_timeout"]
        result = {"status": "infrastructure_error", "retryable": True}
        def remaining(maximum):
            value = min(maximum, int(deadline - time.monotonic()))
            if value <= 0:
                raise RuntimeError("Total job deadline exceeded")
            return value
        try:
            if self.store:
                self.store.set_meta("current", {"job": job["id"], "stage": "starting_vm", "since": time.time()})
                self.store.publish()
            self.require(self.command(["clone", self.config["template"], job["vm_name"]], directory / "clone.log", remaining(180)), "VM clone failed")
            self.require(self.command(["set", job["vm_name"], "--cpu", "4", "--memory", "8192"], directory / "configure.log", remaining(30)), "VM configuration failed")
            self.vm_log = (directory / "vm.log").open("wb")
            self.vm_process = subprocess.Popen([self.config["tart"], "run", job["vm_name"], "--no-graphics", "--no-audio", "--no-clipboard", "--no-usb-accessories"],
                                               stdin=subprocess.DEVNULL, stdout=self.vm_log, stderr=subprocess.STDOUT, start_new_session=True)
            boot_deadline = min(deadline, time.monotonic() + self.config["boot_timeout"])
            while True:
                ready = self.command(["exec", job["vm_name"], "/usr/bin/true"], directory / "ready.log", remaining(15))
                if ready["returncode"] == 0 and not ready["timed_out"]:
                    break
                if self.stop.is_set() or time.monotonic() >= boot_deadline or self.vm_process.poll() is not None:
                    raise RuntimeError("VM guest agent did not become ready")
                self.stop.wait(5)
            if self.store:
                self.store.set_meta("current", {"job": job["id"], "stage": "checkout", "since": time.time()})
                self.store.publish()
            setup = self.command(["exec", "-i", job["vm_name"]] + SAFE_GUEST_ENV + ["/bin/bash", "-s", "--", self.config["repository"],
                                 str(job["pr_number"]), job["head_sha"], job["base_sha"]], directory / "setup.log", remaining(self.config["setup_timeout"]), SETUP_SCRIPT)
            if setup["returncode"] in (43, 44, 45, 46) and not setup["timed_out"]:
                result = {"status": {43: "merge_conflict", 44: "revision_unavailable", 45: "revision_mismatch", 46: "environment_error"}[setup["returncode"]], "retryable": False, "setup": setup}
            else:
                self.require(setup, "Checkout/integration failed")
                integrated = self.command(["exec", job["vm_name"], "/bin/cat", GUEST_ROOT + "/integration-sha"], directory / "integration-sha", 30, limit=1024)
                self.require(integrated, "Could not read integrated revision")
                integration_sha = valid_revision((directory / "integration-sha").read_text().strip())
                result = self.pipeline(job, directory, deadline)
                result["integration_sha"] = integration_sha
        except Exception as error:
            result = {"status": "infrastructure_error", "retryable": True, "error": str(error), "log_directory": str(directory)}
        finally:
            try:
                self.cleanup(job["vm_name"], directory)
            except Exception as error:
                result["prior_status"] = result["status"]
                result.update(status="cleanup_failed", retryable=False, error=str(error))
        result.update(head_sha=job["head_sha"], base_sha=job["base_sha"], completed_at=time.time())
        atomic_json(directory / "result.json", result)
        return result


def recover(store, runner, config):
    for job in store.running():
        directory = runner.root / "logs" / job["id"] / str(job["attempts"])
        try:
            runner.cleanup(job["vm_name"], directory)
            result = {"status": "infrastructure_error", "retryable": True, "error": "Controller interrupted before recording a result"}
        except Exception as error:
            result = {"status": "cleanup_failed", "retryable": False, "error": str(error)}
        store.finish(job, result, config)


def prune_logs(store, config):
    """Remove old logs only for terminal jobs; retain their SQLite summaries."""
    import shutil
    cutoff = time.time() - config["log_retention_days"] * 86400
    with store.connect() as connection:
        rows = connection.execute("SELECT id FROM jobs WHERE updated_at<? AND status NOT IN ('queued','running','retry_wait','cleanup_failed')", (cutoff,)).fetchall()
    for row in rows:
        identifier = row[0]
        if re.fullmatch(r"[0-9a-f]{20}", identifier):
            directory = store.root / "logs" / identifier
            if directory.is_dir() and not directory.is_symlink():
                shutil.rmtree(str(directory))


def run_service(store, config, once=False):
    store.set_meta("started_at", time.time())
    store.set_meta("stopped_at", None)
    stop = threading.Event()
    runner = Runner(store.root, config, store, stop)
    poller = Poller(store, config)
    for signum in (signal.SIGTERM, signal.SIGINT):
        signal.signal(signum, lambda *_: stop.set())
    recover(store, runner, config)
    if store.snapshot()["counts"].get("cleanup_failed"):
        raise RuntimeError("A VM could not be cleaned; resolve cleanup_failed before running more jobs")
    failures = [0]
    def poll_once():
        try:
            delay = poller.poll()
            failures[0] = 0
        except Exception as error:
            failures[0] += 1
            delay = error.delay if isinstance(error, RateLimited) else min(3600, config["poll_seconds"] * 2 ** min(failures[0], 4))
            store.set_meta("poll_error", {"at": time.time(), "error": str(error), "retry_in": delay})
        store.publish()
        return delay
    def polling():
        while not stop.is_set():
            until = time.monotonic() + poll_once()
            while not stop.is_set() and time.monotonic() < until:
                store.set_meta("heartbeat", {"at": time.time(), "pid": os.getpid()})
                store.publish()
                stop.wait(min(30, max(0, until - time.monotonic())))
    poll_thread = None
    if once:
        poll_once()
    else:
        poll_thread = threading.Thread(target=polling, daemon=True)
        poll_thread.start()
    try:
        while not stop.is_set():
            store.set_meta("heartbeat", {"at": time.time(), "pid": os.getpid()})
            job = store.claim()
            if job is None:
                store.set_meta("current", None)
                store.publish()
                prune_logs(store, config)
                if once:
                    break
                stop.wait(10)
                continue
            store.publish()
            result = runner.execute(job)
            store.finish(job, result, config)
            store.set_meta("current", None)
            store.publish()
            if result["status"] == "cleanup_failed":
                raise RuntimeError("Stopping queue because disposable VM cleanup failed")
    finally:
        stop.set()
        if poll_thread:
            poll_thread.join(timeout=35)
        store.set_meta("stopped_at", time.time())
        store.publish()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path.home() / "ThoughtStreamCI")
    parser.add_argument("--once", action="store_true", help="Poll once and drain currently ready jobs")
    parser.add_argument("command", nargs="?", choices=("watch", "run", "status", "poll", "enqueue-baseline"), default="watch")
    parser.add_argument("sha", nargs="?", help="Exact SHA for enqueue-baseline")
    parser.add_argument("--sha", dest="explicit_sha", help="Exact SHA for enqueue-baseline")
    args = parser.parse_args(argv)
    root = args.root.expanduser().resolve()
    config = load_config(root)
    store = Store(root)
    if args.command == "status":
        print(json.dumps(store.snapshot(), indent=2, sort_keys=True))
        return 0
    if args.command == "enqueue-baseline":
        revision = valid_revision(args.explicit_sha or args.sha)
        identifier, added = store.enqueue(0, revision, revision)
        store.publish()
        print(json.dumps({"job": identifier, "added": added}))
        return 0
    with (root / "watcher.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError("Another watcher already owns this state directory")
        run_service(store, config, args.once or args.command == "poll")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, RuntimeError) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
