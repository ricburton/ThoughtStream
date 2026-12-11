#!/usr/bin/env python3
"""Test release state transitions without uploading or contacting Apple."""

import copy
from contextlib import redirect_stderr, redirect_stdout
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest import mock

SPEC = importlib.util.spec_from_file_location("testflight", Path(__file__).resolve().parents[1] / "TestFlight.py")
tf = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(tf)


class FakeApple:
    def __init__(self, internal=True):
        self.internal, self.assigned = internal, False
        self.processing, self.review = "VALID", None
        self.external = "READY_FOR_BETA_SUBMISSION"
        self.available = True
        self.posts = []
        self.extra = []
        self.fail_submission = False
        self.missing_description = False
        self.review_busy = False
        self.notes = []
        self.confirm_notes = True
        self.groups = [{"id": "group", "attributes": {"name": "IP", "isInternalGroup": internal}}]
        self.auto_notify, self.confirm_auto_notify = True, True
        self.patches = []

    def version(self, identifier="version", version="0.1.0", platform="IOS"):
        return {"id": identifier, "type": "preReleaseVersions", "attributes": {"version": version, "platform": platform}}

    def build(self, identifier="build", version_id="version", number="3"):
        return {"id": identifier, "type": "builds", "attributes": {"version": number, "processingState": self.processing, "expired": False},
                "relationships": {"preReleaseVersion": {"data": {"id": version_id, "type": "preReleaseVersions"}},
                                  "buildBetaDetail": {"data": {"id": "detail", "type": "buildBetaDetails"}},
                                  "betaAppReviewSubmission": {"data": {"id": "review", "type": "betaAppReviewSubmissions"}}}}

    def collection(self, path, params=None):
        if path == "/v1/apps":
            return {"data": [{"id": "app", "attributes": {"bundleId": "app.thoughtstream.mobile"}}]}
        if path == "/v1/apps/app/betaGroups":
            return {"data": self.groups}
        if path == "/v1/builds":
            result = {"data": ([self.build()] if self.available else []) + [pair[0] for pair in self.extra],
                      "included": [self.version()] + [pair[1] for pair in self.extra]}
            if self.review_busy and "filter[version]" not in params:
                prior = self.build("prior", number="2")
                prior["relationships"]["betaAppReviewSubmission"]["data"]["id"] = "prior-review"
                result["data"].append(prior)
                result["included"].append({"id": "prior-review", "type": "betaAppReviewSubmissions", "attributes": {"betaReviewState": "IN_REVIEW"}})
            return result
        if path == "/v1/builds/build/relationships/betaGroups":
            return {"data": [{"id": "group", "type": "betaGroups"}] if self.assigned else []}
        if path == "/v1/apps/app/betaAppLocalizations":
            return {"data": [{"id": "locale", "attributes": {"description": "" if self.missing_description else "Description"}}]}
        if path == "/v1/builds/build/betaBuildLocalizations":
            return {"data": self.notes}
        raise AssertionError((path, params))

    def request(self, method, path, data=None, params=None):
        if method == "GET" and path == "/v1/builds/build":
            included = [self.version(), {"id": "detail", "type": "buildBetaDetails", "attributes": {
                "internalBuildState": "IN_BETA_TESTING" if self.assigned else "READY_FOR_BETA_TESTING",
                "externalBuildState": self.external, "autoNotifyEnabled": self.auto_notify}}]
            if self.review:
                included.append({"id": "review", "type": "betaAppReviewSubmissions", "attributes": {"betaReviewState": self.review}})
            return {"data": self.build(), "included": included}
        if method == "PATCH" and path == "/v1/buildBetaDetails/detail":
            self.patches.append((path, copy.deepcopy(data)))
            if self.confirm_auto_notify:
                self.auto_notify = data["data"]["attributes"]["autoNotifyEnabled"]
            return {}
        if method == "POST":
            self.posts.append((path, copy.deepcopy(data)))
            if path == "/v1/betaGroups/group/relationships/builds":
                self.assigned = True
            elif path == "/v1/betaAppReviewSubmissions":
                if self.fail_submission:
                    raise tf.ReleaseError("Connection lost after sending")
                self.review = "WAITING_FOR_REVIEW"
            elif path == "/v1/buildBetaNotifications":
                self.external = "IN_BETA_TESTING"
            elif path == "/v1/betaBuildLocalizations":
                if self.confirm_notes:
                    self.notes = [{"id": "notes", "type": "betaBuildLocalizations", "attributes": data["data"]["attributes"]}]
            else:
                raise AssertionError(path)
            return {}
        raise AssertionError((method, path, data, params))


class TestFlightTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / "receipt.json"
        self.now = 0
        self.receipt = {"identity": {"bundle_id": "app.thoughtstream.mobile", "version": "0.1.0", "build_number": "3", "platform": "IOS"},
                        "group": "IP", "policy": {"review": "auto", "notify_testers": False, "wait_for_testing": False}}

    def finalizer(self, api, timeout=3):
        return tf.Finalizer(api, self.receipt, self.path, timeout=timeout, interval=1,
                            clock=lambda: self.now, sleep=lambda seconds: setattr(self, "now", self.now + seconds))

    def test_internal_assignment_verified_without_external_review(self):
        api = FakeApple()
        result = self.finalizer(api).run()
        self.assertEqual(result["outcome"], "testing")
        self.assertTrue(result["group_assigned"])
        self.assertEqual([path for path, _ in api.posts], ["/v1/betaGroups/group/relationships/builds"])
        self.assertEqual(json.loads(self.path.read_text())["build_id"], "build")

    def test_external_submission_is_not_reported_as_approval(self):
        api = FakeApple(internal=False)
        result = self.finalizer(api).run()
        self.assertEqual(result["outcome"], "submitted")
        self.assertEqual(result["review_state"], "WAITING_FOR_REVIEW")
        self.assertIn("approval", result["detail"])
        self.assertEqual(len(api.posts), 2)

    def test_existing_review_is_not_submitted_twice_on_resume(self):
        api = FakeApple(internal=False)
        api.assigned, api.review = True, "IN_REVIEW"
        self.receipt["pending_actions"] = {"submit_review": "earlier"}
        result = self.finalizer(api).run()
        self.assertEqual(result["outcome"], "submitted")
        self.assertEqual(api.posts, [])
        self.assertNotIn("submit_review", result["pending_actions"])

    def test_wrong_version_or_platform_never_selected(self):
        api = FakeApple()
        api.available = False
        api.extra = [(api.build("wrong-version", "v2"), api.version("v2", "0.2.0")),
                     (api.build("wrong-platform", "mac"), api.version("mac", platform="MAC_OS"))]
        with self.assertRaises(tf.Pending):
            self.finalizer(api).run()
        self.assertEqual(api.posts, [])
        self.assertIsNone(self.receipt["build_id"])

    def test_processing_timeout_preserves_receipt_and_does_not_assign(self):
        api = FakeApple()
        api.processing = "PROCESSING"
        with self.assertRaises(tf.Pending):
            self.finalizer(api).run()
        self.assertEqual(self.receipt["outcome"], "pending")
        self.assertEqual(api.posts, [])
        self.assertEqual(self.now, 3)

    def test_failed_processing_is_terminal(self):
        api = FakeApple()
        api.processing = "INVALID"
        with self.assertRaisesRegex(tf.ReleaseError, "rejected processing"):
            self.finalizer(api).run()
        self.assertEqual(api.posts, [])

    def test_uncertain_submission_is_not_repeated(self):
        api = FakeApple(internal=False)
        api.assigned, api.fail_submission = True, True
        with self.assertRaisesRegex(tf.ReleaseError, "Connection lost"):
            self.finalizer(api).run()
        self.assertIn("submit_review", json.loads(self.path.read_text())["pending_actions"])
        api.fail_submission = False
        with self.assertRaises(tf.Pending):
            self.finalizer(api).run()
        self.assertEqual(len(api.posts), 1)

    def test_missing_metadata_does_not_submit(self):
        api = FakeApple(internal=False)
        api.assigned, api.missing_description = True, True
        with self.assertRaisesRegex(tf.ReleaseError, "description"):
            self.finalizer(api).run()
        self.assertEqual(api.posts, [])

    def test_other_build_in_review_is_waited_for(self):
        api = FakeApple(internal=False)
        api.assigned, api.review_busy = True, True
        with self.assertRaises(tf.Pending):
            self.finalizer(api).run()
        self.assertIn("Build 2", self.receipt["detail"])
        self.assertEqual(api.posts, [])

    def test_approved_build_notifies_and_waits_for_testing_when_requested(self):
        api = FakeApple(internal=False)
        api.assigned, api.review, api.external = True, "APPROVED", "READY_FOR_BETA_TESTING"
        self.receipt["policy"].update(notify_testers=True, wait_for_testing=True)
        result = self.finalizer(api).run()
        self.assertEqual(result["outcome"], "testing")
        self.assertEqual([path for path, _ in api.posts], ["/v1/buildBetaNotifications"])

    def test_readonly_status_never_mutates(self):
        api = FakeApple(internal=False)
        self.finalizer(api).run(inspect_only=True)
        self.assertEqual(api.posts, [])
        self.assertFalse(self.receipt["group_assigned"])

    def test_requested_notes_are_read_back_before_success(self):
        api = FakeApple()
        api.assigned = True
        self.receipt["whats_new"] = "Verify the connection screen."
        result = self.finalizer(api).run()
        self.assertEqual(result["outcome"], "testing")
        self.assertIn("notes_verified_at", result)
        self.assertNotIn("notes", result["pending_actions"])
        self.assertEqual([path for path, _ in api.posts], ["/v1/betaBuildLocalizations"])

    def test_uncertain_notes_do_not_report_distribution_complete(self):
        api = FakeApple()
        api.assigned, api.confirm_notes = True, False
        self.receipt["whats_new"] = "Verify the connection screen."
        with self.assertRaises(tf.Pending):
            self.finalizer(api).run()
        self.assertEqual(self.receipt["outcome"], "pending")
        self.assertNotIn("notes_verified_at", self.receipt)
        self.assertIn("notes", self.receipt["pending_actions"])
        self.assertEqual([path for path, _ in api.posts], ["/v1/betaBuildLocalizations"])

    def test_wait_for_testing_does_not_succeed_when_review_is_disabled(self):
        api = FakeApple(internal=False)
        api.assigned = True
        self.receipt["policy"].update(review="never", wait_for_testing=True)
        with self.assertRaises(tf.Pending):
            self.finalizer(api).run()
        self.assertEqual(self.receipt["outcome"], "pending")
        self.assertEqual(api.posts, [])

    def test_resumed_group_is_pinned_when_its_name_is_reused(self):
        api = FakeApple()
        self.receipt["group_id"] = "group"
        api.groups[0]["attributes"]["name"] = "Original testers"
        api.groups.append({"id": "replacement", "attributes": {"name": "IP", "isInternalGroup": False}})
        _, group = self.finalizer(api).app_and_group()
        self.assertEqual(group["id"], "group")
        self.assertEqual(self.receipt["group_name"], "Original testers")
        self.assertTrue(self.receipt["internal_group"])

    def test_missing_pinned_group_cannot_select_another_with_the_same_name(self):
        api = FakeApple()
        self.receipt["group_id"] = "removed-group"
        with self.assertRaisesRegex(tf.ReleaseError, "removed-group"):
            self.finalizer(api).app_and_group()
        self.assertEqual(self.receipt["group_id"], "removed-group")
        self.assertEqual(api.posts, [])

    def test_automatic_notification_setting_is_read_back_before_submitted(self):
        api = FakeApple(internal=False)
        api.assigned, api.review, api.auto_notify = True, "WAITING_FOR_REVIEW", False
        self.receipt["policy"]["notify_testers"] = True
        result = self.finalizer(api).run()
        self.assertEqual(result["outcome"], "submitted")
        self.assertTrue(result["auto_notify_enabled"])
        self.assertIn("auto_notify_verified_at", result)
        self.assertEqual(len(api.patches), 1)
        self.assertEqual(self.now, 1)

    def test_unconfirmed_notification_setting_cannot_report_submitted(self):
        api = FakeApple(internal=False)
        api.assigned, api.review = True, "WAITING_FOR_REVIEW"
        api.auto_notify, api.confirm_auto_notify = False, False
        self.receipt["policy"]["notify_testers"] = True
        with self.assertRaises(tf.Pending):
            self.finalizer(api).run()
        self.assertEqual(self.receipt["outcome"], "pending")
        self.assertFalse(self.receipt["auto_notify_enabled"])
        self.assertNotIn("auto_notify_verified_at", self.receipt)

    def test_status_clears_old_build_state_when_exact_build_is_not_found(self):
        api = FakeApple()
        api.available = False
        self.receipt.update(build_id="earlier", group_assigned=True, processing_state="VALID",
                            internal_state="IN_BETA_TESTING", external_state="IN_BETA_TESTING", review_state="APPROVED")
        result = self.finalizer(api).run(inspect_only=True)
        self.assertEqual(result["outcome"], "not_found")
        for field in ("build_id", "group_assigned", "processing_state", "internal_state", "external_state", "review_state"):
            self.assertIsNone(result[field])

    def test_testing_confirms_previous_review_submission(self):
        api = FakeApple(internal=False)
        api.assigned, api.external = True, "IN_BETA_TESTING"
        self.receipt["pending_actions"] = {"submit_review": "earlier", "notify_testers": "earlier"}
        result = self.finalizer(api).run()
        self.assertEqual(result["outcome"], "testing")
        self.assertEqual(result["pending_actions"], {})

    def test_archive_identity_comes_from_device_app(self):
        app = Path(self.temp.name) / "Example.xcarchive/Products/Applications/ThoughtStream.app"
        app.mkdir(parents=True)
        info = {"CFBundleIdentifier": "app.thoughtstream.mobile", "CFBundleShortVersionString": "0.1.0",
                "CFBundleVersion": "3", "CFBundleSupportedPlatforms": ["iPhoneOS"]}
        (app / "Info.plist").write_bytes(plistlib.dumps(info))
        self.assertEqual(tf.archive_identity(app.parents[2]), self.receipt["identity"])
        info["CFBundleSupportedPlatforms"] = ["iPhoneSimulator"]
        (app / "Info.plist").write_bytes(plistlib.dumps(info))
        with self.assertRaisesRegex(tf.ReleaseError, "device archive"):
            tf.archive_identity(app.parents[2])

    def archive(self, path, number="3"):
        app = path / "Products/Applications/ThoughtStream.app"
        app.mkdir(parents=True)
        (app / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "app.thoughtstream.mobile", "CFBundleShortVersionString": "0.1.0",
            "CFBundleVersion": number, "CFBundleSupportedPlatforms": ["iPhoneOS"]}))
        return path

    def run_command(self, api, arguments, run_xcode):
        credentials = mock.Mock()
        credentials.xcode_arguments.return_value = ["-authenticationKeyID", "fixture-key-id"]
        with mock.patch.object(tf, "Credentials", return_value=credentials), \
                mock.patch.object(tf, "AppleAPI", return_value=api), \
                mock.patch.object(tf, "run_xcode", side_effect=run_xcode) as xcode, \
                redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            result = tf.main(arguments)
        return result, xcode

    def test_release_isolates_source_and_preserves_uploaded_build_number(self):
        source_root = Path(self.temp.name) / "project"
        (source_root / "iOS/ThoughtStream.xcodeproj").mkdir(parents=True)
        (source_root / "iOS/Source.swift").write_text("original source")
        work = (Path(self.temp.name) / "release").resolve()
        api = FakeApple()
        api.available = False
        commands = []

        def run_xcode(arguments, log):
            commands.append(arguments)
            if arguments[-1] == "archive":
                project = Path(arguments[arguments.index("-project") + 1])
                self.assertEqual(project.parent, work / "Source")
                self.assertEqual((project.parent / "Source.swift").read_text(), "original source")
                self.assertIn("CURRENT_PROJECT_VERSION=3", arguments)
                self.archive(Path(arguments[arguments.index("-archivePath") + 1]))
            else:
                options_path = Path(arguments[arguments.index("-exportOptionsPlist") + 1])
                options = plistlib.loads(options_path.read_bytes())
                self.assertFalse(options["manageAppVersionAndBuildNumber"])
                self.assertEqual(options["destination"], "upload")
                api.available, api.assigned = True, True

        with mock.patch.object(tf, "ROOT", source_root):
            result, _ = self.run_command(api, ["release", "--build-number", "3", "--work-dir", str(work)], run_xcode)
        self.assertEqual(result, 0)
        self.assertEqual(len(commands), 2)
        receipt = json.loads((work / "testflight.json").read_text())
        self.assertEqual(receipt["identity"], self.receipt["identity"])
        self.assertEqual(receipt["outcome"], "testing")
        self.assertEqual(receipt["group"], "IP")
        self.assertEqual(receipt["policy"]["review"], "auto")
        self.assertIn("upload_command_succeeded_at", receipt)
        self.assertEqual(receipt["source_snapshot"]["sha256"], tf.snapshot_hashes(work / "Source"))
        self.assertEqual(json.loads((work / "source-manifest.json").read_text()), receipt["source_snapshot"])
        self.assertNotIn("fixture-key-id", json.dumps(receipt))

    def test_source_snapshot_retries_a_concurrent_edit(self):
        source = Path(self.temp.name) / "iOS"
        source.mkdir()
        (source / "Source.swift").write_text("before")
        destination = Path(self.temp.name) / "snapshot"
        original_copy = tf.shutil.copytree
        calls = []

        def copy_then_edit(*args, **kwargs):
            result = original_copy(*args, **kwargs)
            calls.append(None)
            if len(calls) == 1:
                (source / "Source.swift").write_text("after")
            return result

        with mock.patch.object(tf.shutil, "copytree", side_effect=copy_then_edit):
            result = tf.snapshot_ios_source(source, destination, pause=lambda _: None)
        self.assertEqual(len(calls), 2)
        self.assertEqual((destination / "Source.swift").read_text(), "after")
        self.assertEqual(result["sha256"], tf.snapshot_hashes(source))

    def test_changing_source_cannot_reach_archive_or_upload(self):
        source_root = Path(self.temp.name) / "project"
        source = source_root / "iOS"
        source.mkdir(parents=True)
        (source / "Source.swift").write_text("initial")
        original_copy = tf.shutil.copytree
        edits = []

        def copy_then_edit(*args, **kwargs):
            result = original_copy(*args, **kwargs)
            edits.append(None)
            (source / "Source.swift").write_text("edit " + str(len(edits)))
            return result

        def snapshot_without_delay(source, destination):
            return snapshot(source, destination, pause=lambda _: None)

        snapshot = tf.snapshot_ios_source
        credentials = mock.Mock()
        credentials.xcode_arguments.return_value = []
        with mock.patch.object(tf, "ROOT", source_root), \
                mock.patch.object(tf, "Credentials", return_value=credentials), \
                mock.patch.object(tf, "AppleAPI") as api, \
                mock.patch.object(tf, "run_xcode") as xcode, \
                mock.patch.object(tf.shutil, "copytree", side_effect=copy_then_edit), \
                mock.patch.object(tf, "snapshot_ios_source", side_effect=snapshot_without_delay):
            with self.assertRaisesRegex(tf.ReleaseError, "source changed"):
                tf.main(["release", "--build-number", "3", "--work-dir", str(Path(self.temp.name) / "release")])
        self.assertEqual(len(edits), 3)
        xcode.assert_not_called()
        api.return_value.request.assert_not_called()
        api.return_value.collection.assert_not_called()

    def test_uncertain_upload_resume_never_repeats_upload(self):
        archive = self.archive(Path(self.temp.name) / "ThoughtStream.xcarchive")
        api = FakeApple()
        api.available = False
        result, upload = self.run_command(api, ["upload", "--archive", str(archive), "--receipt", str(self.path)],
                                          tf.ReleaseError("Upload outcome is unknown"))
        self.assertEqual(result, 1)
        upload.assert_called_once()
        receipt = json.loads(self.path.read_text())
        self.assertIn("upload_attempted_at", receipt)
        self.assertNotIn("upload_command_succeeded_at", receipt)
        self.assertEqual(receipt["outcome"], "failed")

        api.available, api.assigned = True, True
        result, upload = self.run_command(api, ["finalize", "--resume", str(self.path)],
                                          AssertionError("Resume must not upload"))
        self.assertEqual(result, 0)
        upload.assert_not_called()
        self.assertEqual(json.loads(self.path.read_text())["outcome"], "testing")

    def test_existing_exact_build_rejects_upload(self):
        archive = self.archive(Path(self.temp.name) / "ThoughtStream.xcarchive")
        result, upload = self.run_command(FakeApple(), ["upload", "--archive", str(archive), "--receipt", str(self.path)],
                                          AssertionError("Existing build must not upload"))
        self.assertEqual(result, 1)
        upload.assert_not_called()
        receipt = json.loads(self.path.read_text())
        self.assertEqual(receipt["outcome"], "failed")
        self.assertNotIn("upload_attempted_at", receipt)
        self.assertIn("already exists", receipt["detail"])

    def test_existing_receipt_cannot_be_overwritten_by_a_new_upload(self):
        original = json.dumps({"upload_attempted_at": "earlier", "outcome": "failed"})
        self.path.write_text(original)
        with self.assertRaisesRegex(tf.ReleaseError, "receipt already exists"):
            self.run_command(FakeApple(), ["upload", "--receipt", str(self.path)],
                             AssertionError("Existing receipt must be preserved"))
        self.assertEqual(self.path.read_text(), original)

    def test_xcode_account_upload_requires_verification_and_cannot_be_replayed(self):
        archive = self.archive(Path(self.temp.name) / "ThoughtStream.xcarchive")
        args = ["upload", "--xcode-account", "--archive", str(archive), "--receipt", str(self.path),
                "--team-id", "TEAM", "--bundle-id", "app.thoughtstream.mobile",
                "--version", "0.1.0", "--build-number", "3"]
        with mock.patch.object(tf, "run_xcode") as xcode, mock.patch.object(tf, "Credentials") as credentials, \
                redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            self.assertEqual(tf.main(args), 2)
            credentials.assert_not_called()
            command = xcode.call_args.args[0]
            self.assertIn("-allowProvisioningUpdates", command)
            self.assertNotIn("-authenticationKeyPath", command)
            options = Path(command[command.index("-exportOptionsPlist") + 1])
            self.assertEqual(plistlib.loads(options.read_bytes())["teamID"], "TEAM")
            receipt = json.loads(self.path.read_text())
            self.assertEqual(receipt["outcome"], "pending")
            self.assertIn("upload_command_succeeded_at", receipt)
            self.assertNotIn("group_assigned", receipt)
            with self.assertRaisesRegex(tf.ReleaseError, "receipt already exists"):
                tf.main(args)
            xcode.assert_called_once()
        result, xcode = self.run_command(FakeApple(), ["finalize", "--resume", str(self.path), "--poll-interval", "0.01"],
                                          AssertionError("Resume must never upload again"))
        self.assertEqual(result, 0)
        xcode.assert_not_called()
        self.assertEqual(json.loads(self.path.read_text())["outcome"], "testing")

    def test_xcode_account_refuses_incomplete_or_mismatched_build_identity(self):
        archive = self.archive(Path(self.temp.name) / "ThoughtStream.xcarchive")
        args = ["upload", "--xcode-account", "--archive", str(archive), "--receipt", str(self.path)]
        with mock.patch.object(tf, "run_xcode") as xcode:
            with self.assertRaisesRegex(tf.ReleaseError, "require --team-id"):
                tf.main(args)
            with self.assertRaisesRegex(tf.ReleaseError, "does not match"):
                tf.main(args + ["--team-id", "TEAM", "--bundle-id", "app.thoughtstream.mobile",
                                "--version", "0.1.0", "--build-number", "4"])
            xcode.assert_not_called()
        self.assertFalse(self.path.exists())

    def test_jwt_only_upload_fails_before_recording_an_attempt(self):
        archive = self.archive(Path(self.temp.name) / "ThoughtStream.xcarchive")
        with mock.patch.dict(tf.os.environ, {"ASC_JWT": "fixture-token"}, clear=True), \
                mock.patch.object(tf, "AppleAPI") as api, mock.patch.object(tf, "run_xcode") as xcode:
            with self.assertRaisesRegex(tf.ReleaseError, "Uploading requires"):
                tf.main(["upload", "--archive", str(archive), "--receipt", str(self.path)])
        api.assert_not_called()
        xcode.assert_not_called()
        self.assertFalse(self.path.exists())

    def test_explicit_group_change_replaces_pinned_group(self):
        api = FakeApple()
        api.groups.append({"id": "other", "attributes": {"name": "Other testers", "isInternalGroup": False}})
        self.receipt.update(group_id="group", group_name="IP", internal_group=True, group_assigned=True)
        self.path.write_text(json.dumps(self.receipt))
        result, xcode = self.run_command(api, ["status", "--resume", str(self.path), "--group", "Other testers"],
                                         AssertionError("Status must not upload"))
        self.assertEqual(result, 0)
        xcode.assert_not_called()
        receipt = json.loads(self.path.read_text())
        self.assertEqual(receipt["group_id"], "other")
        self.assertEqual(receipt["group_name"], "Other testers")
        self.assertFalse(receipt["internal_group"])

    def test_resume_cannot_change_targets_of_uncertain_actions(self):
        for action, flag, target in [("assign_group", "--group", "Other Group"), ("notes", "--locale", "en-GB")]:
            with self.subTest(action=action):
                self.receipt["pending_actions"] = {action: "earlier"}
                original = json.dumps(self.receipt)
                self.path.write_text(original)
                with self.assertRaisesRegex(tf.ReleaseError, "pending"):
                    self.run_command(FakeApple(), ["finalize", "--resume", str(self.path), flag, target],
                                     AssertionError("Resume must not upload"))
                self.assertEqual(self.path.read_text(), original)

    def test_der_signature_becomes_fixed_width_jwt_signature(self):
        der = b"\x30\x07\x02\x02\x00\x80\x02\x01\x01"
        raw = tf.raw_ecdsa_signature(der)
        self.assertEqual(len(raw), 64)
        self.assertEqual(raw[:32], b"\0" * 31 + b"\x80")
        self.assertEqual(raw[32:], b"\0" * 31 + b"\x01")


if __name__ == "__main__":
    unittest.main()
