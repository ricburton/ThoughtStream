#!/usr/bin/env python3
"""Safety and lifecycle checks; no network, real VM, or main app required."""
import concurrent.futures
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
import urllib.error

import pr_watcher as watcher


HEAD = "a" * 40
BASE = "b" * 40
OTHER = "c" * 40
REPORT = b'<testsuites><testsuite><testcase name="one"/><testcase name="two"><skipped/></testcase></testsuite></testsuites>'


def result(code=0, timed_out=False):
    return {"returncode": code, "timed_out": timed_out, "interrupted": False, "truncated": False, "log": "fixture.log"}


def xctest_output(outcomes=("passed",), reported=None):
    reported = outcomes.count("failed") if reported is None else reported
    skipped = outcomes.count("skipped")
    lines = ["Test Suite 'All tests' started at 2026-11-30 15:00:00.000."]
    for index, outcome in enumerate(outcomes):
        lines.append("Test Case '-[ProbeTests.ProbeTests test{}]' {} (0.001 seconds).".format(index, outcome))
    state = "failed" if reported else "passed"
    lines.append("Test Suite 'All tests' {} at 2026-11-30 15:00:01.000.".format(state))
    skip_text = "{} tests skipped and ".format(skipped) if skipped else ""
    lines.append("\t Executed {} tests, with {}{} failures (0 unexpected) in 1.000 (1.000) seconds".format(len(outcomes), skip_text, reported))
    lines.append("Test run with 0 tests in 0 suites passed after 0.001 seconds.")
    return ("\n".join(lines) + "\n").encode()


class Fixture(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.config = dict(watcher.DEFAULTS)
        self.store = watcher.Store(self.root)

    def tearDown(self):
        self.temporary.cleanup()

    def job(self):
        self.store.enqueue(7, HEAD, BASE)
        return self.store.claim()


class StoreTests(Fixture):
    def test_deduplicates_exact_pair_but_retests_changed_base_and_head(self):
        first, added = self.store.enqueue(7, HEAD, BASE)
        self.assertTrue(added)
        self.assertEqual((first, False), self.store.enqueue(7, HEAD, BASE))
        self.assertTrue(self.store.enqueue(7, HEAD, OTHER)[1])
        self.assertTrue(self.store.enqueue(7, OTHER, BASE)[1])
        self.assertEqual(self.store.snapshot()["counts"], {"queued": 3})

    def test_claim_is_atomic_across_workers(self):
        self.store.enqueue(7, HEAD, BASE)
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as executor:
            claims = list(executor.map(lambda _: self.store.claim(), range(8)))
        self.assertEqual(sum(claim is not None for claim in claims), 1)
        self.assertEqual(self.store.running()[0]["attempts"], 1)

    def test_restart_does_not_rerun_completed_revision(self):
        job = self.job()
        self.store.finish(job, {"status": "passed", "retryable": False}, self.config)
        restored = watcher.Store(self.root)
        self.assertFalse(restored.enqueue(7, HEAD, BASE)[1])
        self.assertIsNone(restored.claim())

    def test_infrastructure_retry_is_delayed_and_bounded(self):
        job = self.job()
        self.store.finish(job, {"status": "infrastructure_error", "retryable": True}, self.config)
        self.assertIsNone(self.store.claim())
        for attempt in (2, 3):
            with self.store.connect() as connection:
                connection.execute("UPDATE jobs SET next_attempt=0")
            job = self.store.claim()
            self.assertEqual(job["attempts"], attempt)
            self.store.finish(job, {"status": "infrastructure_error", "retryable": True}, self.config)
        self.assertEqual(self.store.snapshot()["counts"], {"infrastructure_error": 1})
        self.assertIsNone(self.store.claim())

    def test_recovery_cleans_recorded_vm_before_retrying(self):
        job = self.job()
        runner = mock.Mock(root=self.root)
        watcher.recover(self.store, runner, self.config)
        runner.cleanup.assert_called_once_with(job["vm_name"], self.root / "logs" / job["id"] / "1")
        self.assertEqual(self.store.snapshot()["counts"], {"retry_wait": 1})

    def test_cleanup_failure_prevents_retry(self):
        self.job()
        runner = mock.Mock(root=self.root)
        runner.cleanup.side_effect = RuntimeError("still running")
        watcher.recover(self.store, runner, self.config)
        self.assertEqual(self.store.snapshot()["counts"], {"cleanup_failed": 1})
        self.assertIsNone(self.store.claim())

    def test_input_validation_rejects_shell_values_and_boolean_number(self):
        for number, head, base in [(True, HEAD, BASE), (-1, HEAD, BASE), (7, "$(touch /tmp/bad)", BASE), (7, HEAD, "../base")]:
            with self.assertRaises(ValueError):
                self.store.enqueue(number, head, base)


class Response(io.BytesIO):
    def __init__(self, body, headers=None):
        super().__init__(json.dumps(body).encode())
        self.headers = headers or {}


class PollTests(Fixture):
    def test_all_pages_enqueued_and_no_authorization_header(self):
        next_url = "https://api.github.com/repos/ricburton/ThoughtStream/pulls?state=open&per_page=100&page=2"
        responses = [Response([{"number": 7, "head": {"sha": HEAD}, "base": {"sha": BASE}}],
                              {"Link": '<' + next_url + '>; rel="next"'}),
                     Response([{"number": 8, "head": {"sha": OTHER}, "base": {"sha": BASE}}])]
        requests = []
        def opener(request, timeout):
            requests.append(request)
            return responses.pop(0)
        delay = watcher.Poller(self.store, self.config, opener).poll()
        self.assertEqual(delay, 300)
        self.assertEqual(len(requests), 2)
        self.assertEqual(self.store.snapshot()["counts"], {"queued": 2})
        self.assertTrue(all(request.get_header("Authorization") is None for request in requests))

    def test_pagination_cannot_redirect_to_other_host(self):
        opener = lambda *_args, **_kwargs: Response([], {"Link": '<https://example.com/private>; rel="next"'})
        with self.assertRaises(ValueError):
            watcher.Poller(self.store, self.config, opener).poll()

    def test_rate_limit_honors_reset_and_retry_after(self):
        self.assertEqual(watcher.rate_delay({"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "150", "Retry-After": "80"}, now=100), 80)
        error = urllib.error.HTTPError("https://api.github.com", 429, "limited", {"Retry-After": "99"}, io.BytesIO(b"rate limited"))
        opener = mock.Mock(side_effect=error)
        with self.assertRaises(watcher.RateLimited) as caught:
            watcher.Poller(self.store, self.config, opener).poll()
        self.assertEqual(caught.exception.delay, 99)
        self.assertEqual(opener.call_count, 1)

    def test_last_success_is_not_updated_on_bad_response(self):
        opener = lambda *_args, **_kwargs: Response({"message": "bad"})
        with self.assertRaises(ValueError):
            watcher.Poller(self.store, self.config, opener).poll()
        self.assertIsNone(self.store.get_meta("poll"))


class EvidenceTests(unittest.TestCase):
    def test_counts_executed_and_skipped(self):
        self.assertEqual(watcher.parse_test_report(REPORT), {"total": 2, "executed": 1, "skipped": 1, "failures": 0, "errors": 0})

    def test_zero_or_all_skipped_is_not_success(self):
        for report in [b"<testsuites/>", b"<testsuite><testcase><skipped/></testcase></testsuite>"]:
            with self.assertRaises(ValueError):
                watcher.parse_test_report(report)

    def test_failures_and_errors_are_preserved(self):
        report = b'<testsuite><testcase><failure/></testcase><testcase><error/></testcase></testsuite>'
        counts = watcher.parse_test_report(report)
        self.assertEqual((counts["failures"], counts["errors"]), (1, 1))

    def test_entities_are_rejected(self):
        with self.assertRaises(ValueError):
            watcher.parse_test_report(b'<!DOCTYPE a [<!ENTITY x "secret">]><testsuite><testcase name="&x;"/></testsuite>')


class XCTestEvidenceTests(unittest.TestCase):
    def test_complete_pass_ignores_trailing_swift_testing_zero(self):
        counts = watcher.parse_xctest_log(xctest_output())
        self.assertEqual((counts["total"], counts["executed"], counts["passed"], counts["failures"]), (1, 1, 1, 0))

    def test_counts_failed_cases_separately_from_assertions(self):
        counts = watcher.parse_xctest_log(xctest_output(("passed", "failed", "skipped"), reported=6))
        self.assertEqual((counts["total"], counts["executed"], counts["skipped"]), (3, 2, 1))
        self.assertEqual((counts["failures"], counts["reported_failures"]), (1, 6))
        self.assertEqual(len(counts["failed_tests"]), 1)

    def test_missing_completion_is_rejected(self):
        with self.assertRaises(ValueError):
            watcher.parse_xctest_log(xctest_output().split(b"Test Suite 'All tests' passed")[0])

    def test_missing_case_or_duplicate_case_is_rejected(self):
        log = xctest_output(("passed", "passed"))
        for invalid in (log.replace(b"test1", b"test0"), log.replace(b"Executed 2 tests", b"Executed 3 tests")):
            with self.assertRaises(ValueError):
                watcher.parse_xctest_log(invalid)

    def test_zero_and_all_skipped_are_rejected(self):
        for outcomes in ((), ("skipped",)):
            with self.assertRaises(ValueError):
                watcher.parse_xctest_log(xctest_output(outcomes))

    def test_ambiguous_runs_and_truncation_are_rejected(self):
        log = xctest_output()
        for invalid in (log + log, log + b"[CI output truncated]"):
            with self.assertRaises(ValueError):
                watcher.parse_xctest_log(invalid)

    def test_inconsistent_summary_is_rejected(self):
        log = xctest_output(("failed",))
        with self.assertRaises(ValueError):
            watcher.parse_xctest_log(log.replace(b"All tests' failed", b"All tests' passed"))
        with self.assertRaises(ValueError):
            watcher.parse_xctest_log(xctest_output(("passed",), reported=1))

    def test_crlf_is_supported(self):
        self.assertEqual(watcher.parse_xctest_log(xctest_output().replace(b"\n", b"\r\n"))["passed"], 1)


class PipelineTests(Fixture):
    def pipeline(self, test_code=0, build_code=0, report=REPORT, transport_timeout=False, prepare_code=0, xctest=None, truncated=False):
        job = self.job()
        directory = self.root / "fixture"
        directory.mkdir()
        runner = watcher.Runner(self.root, self.config)
        stages = []
        def stage(name, *_args):
            stages.append(name)
            if name == "test" and xctest is not None:
                (directory / "test.log").write_bytes(xctest)
            value = result({"prepare": prepare_code, "test": test_code, "build": build_code}[name], name == "test" and transport_timeout)
            value["truncated"] = name == "test" and truncated
            return value
        def command(args, log, *_args, **_kwargs):
            log.write_bytes(report)
            return result()
        runner.stage = stage
        runner.command = command
        output = runner.pipeline(job, directory, time.monotonic() + 100)
        return output, stages

    def test_release_runs_even_when_test_suite_fails(self):
        output, stages = self.pipeline(test_code=1)
        self.assertEqual(stages, ["prepare", "test", "build"])
        self.assertEqual(output["status"], "test_failed")
        self.assertEqual(output["build"]["returncode"], 0)

    def test_broken_source_preparation_is_terminal_not_infrastructure(self):
        output, stages = self.pipeline(prepare_code=1)
        self.assertEqual(stages, ["prepare"])
        self.assertEqual(output["status"], "preparation_failed")
        self.assertFalse(output["retryable"])
        self.assertEqual(output["prepare"]["returncode"], 1)

    def test_passing_suite_and_release_reports_success(self):
        output, stages = self.pipeline()
        self.assertEqual(output["status"], "passed")
        self.assertEqual(stages, ["prepare", "test", "build"])
        self.assertEqual(output["test_counts"]["executed"], 1)

    def test_guest_timeout_still_attempts_release(self):
        output, stages = self.pipeline(test_code=124)
        self.assertEqual(stages[-1], "build")
        self.assertEqual(output["status"], "test_failed")

    def test_transport_timeout_aborts_for_vm_cleanup(self):
        with self.assertRaises(RuntimeError):
            self.pipeline(transport_timeout=True)

    def test_missing_nonzero_evidence_cannot_pass(self):
        output, stages = self.pipeline(report=b"<testsuites/>")
        self.assertEqual(stages[-1], "build")
        self.assertEqual(output["status"], "test_failed")
        self.assertIn("no executed tests", output["test_report_error"])

    def test_complete_xctest_fallback_passes_without_xml(self):
        output, _ = self.pipeline(report=b"cat: no such file", xctest=xctest_output())
        self.assertEqual(output["status"], "passed")
        self.assertEqual(output["test_evidence_source"], "xctest_log")
        self.assertIsNone(output["test_report_error"])

    def test_xctest_failures_remain_failures_and_build_runs(self):
        output, stages = self.pipeline(test_code=1, report=b"<testsuites/>", xctest=xctest_output(("failed",), reported=6))
        self.assertEqual(output["status"], "test_failed")
        self.assertEqual(output["test_counts"]["failures"], 1)
        self.assertEqual(stages[-1], "build")

    def test_nonzero_exit_cannot_pass_with_successful_log(self):
        output, _ = self.pipeline(test_code=1, report=b"", xctest=xctest_output())
        self.assertEqual(output["status"], "test_failed")

    def test_truncated_output_cannot_pass_with_xml(self):
        output, _ = self.pipeline(xctest=xctest_output(), truncated=True)
        self.assertEqual(output["status"], "test_failed")
        self.assertIsNone(output["test_counts"])

    def test_truncated_output_cannot_pass_with_xctest(self):
        output, _ = self.pipeline(report=b"", xctest=xctest_output(), truncated=True)
        self.assertEqual(output["status"], "test_failed")
        self.assertIsNone(output["test_counts"])

    def test_independent_build_failure_and_success(self):
        output, _ = self.pipeline(build_code=1)
        self.assertEqual(output["status"], "build_failed")

    def test_clone_failure_still_cleans_vm_and_is_retryable(self):
        runner = watcher.Runner(self.root, self.config)
        runner.command = mock.Mock(return_value=result(1))
        runner.cleanup = mock.Mock()
        job = self.job()
        output = runner.execute(job)
        self.assertEqual(output["status"], "infrastructure_error")
        self.assertTrue(output["retryable"])
        self.assertEqual(runner.cleanup.call_args.args[0], job["vm_name"])

    def test_cannot_delete_template_or_unrelated_vm(self):
        runner = watcher.Runner(self.root, self.config)
        runner.command = mock.Mock()
        for name in ["thoughtstream-ci-base", "personal-vm", "../vm"]:
            with self.assertRaises(ValueError):
                runner.cleanup(name, self.root)
        runner.command.assert_not_called()


class ProcessTests(Fixture):
    def test_process_timeout_returns_and_records_output(self):
        output = watcher.run_logged([sys.executable, "-c", "import time; print('started', flush=True); time.sleep(20)"],
                                    self.root / "timeout.log", 0.2)
        self.assertTrue(output["timed_out"])
        self.assertIn("started", (self.root / "timeout.log").read_text())

    def test_output_is_bounded_without_blocking_child(self):
        output = watcher.run_logged([sys.executable, "-c", "print('x' * 200000)"], self.root / "output.log", 5, limit=1024)
        self.assertEqual(output["returncode"], 0)
        self.assertTrue(output["truncated"])
        self.assertLess((self.root / "output.log").stat().st_size, 1100)

    def test_stdin_fixed_script_is_delivered(self):
        output = watcher.run_logged(["/bin/bash", "-s", "--", HEAD], self.root / "input.log", 5, 'printf "%s" "$1"')
        self.assertEqual(output["returncode"], 0)
        self.assertEqual((self.root / "input.log").read_text(), HEAD)


class ConfigAndCLITests(Fixture):
    def test_installer_config_aliases(self):
        (self.root / "config.json").write_text(json.dumps({"repo": "ricburton/ThoughtStream", "tart_path": "/tmp/tart",
                                                         "base_vm": "base-vm", "poll_interval_seconds": 500, "job_timeout_seconds": 1234}))
        loaded = watcher.load_config(self.root)
        self.assertEqual((loaded["tart"], loaded["template"], loaded["poll_seconds"], loaded["job_timeout"]),
                         ("/tmp/tart", "base-vm", 500, 1234))

    def test_enqueue_baseline_cli_needs_no_network_or_vm(self):
        with mock.patch("sys.stdout", new=io.StringIO()):
            self.assertEqual(watcher.main(["--root", str(self.root), "enqueue-baseline", "--sha", HEAD]), 0)
        job = self.store.claim()
        self.assertEqual((job["pr_number"], job["head_sha"], job["base_sha"]), (0, HEAD, HEAD))


if __name__ == "__main__":
    unittest.main()
