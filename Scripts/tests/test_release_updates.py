import importlib.util
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("release_beta", ROOT / "Scripts/Release-Beta.py")
RELEASE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(RELEASE)


class ReleaseUpdateSettingsTests(unittest.TestCase):
    def setUp(self):
        self.info = plistlib.loads((ROOT / "Info.plist").read_bytes())

    def test_current_bundle_supports_private_signed_updates(self):
        RELEASE.validate_update_settings(self.info)

    def test_profiling_cannot_be_enabled_or_left_implicit(self):
        for value in (True, None, "false", 0):
            with self.subTest(value=value):
                self.info["SUEnableSystemProfiling"] = value
                with self.assertRaises(SystemExit):
                    RELEASE.validate_update_settings(self.info)

    def test_missing_checks_or_signatures_block_release(self):
        for key in ("SUEnableAutomaticChecks", "SURequireSignedFeed", "SUVerifyUpdateBeforeExtraction"):
            with self.subTest(key=key):
                info = dict(self.info, **{key: False})
                with self.assertRaises(SystemExit):
                    RELEASE.validate_update_settings(info)

    def test_installation_always_requires_a_choice(self):
        for key in ("SUAllowsAutomaticUpdates", "SUAutomaticallyUpdate"):
            with self.subTest(key=key):
                with self.assertRaises(SystemExit):
                    RELEASE.validate_update_settings(dict(self.info, **{key: True}))

    def test_feed_cannot_include_a_tracking_query(self):
        self.info["SUFeedURL"] += "?device=example"
        with self.assertRaises(SystemExit):
            RELEASE.validate_update_settings(self.info)

    def test_missing_or_invalid_update_key_blocks_release(self):
        for value in (None, "", "not base64!", "YWJj"):
            with self.subTest(value=value):
                with self.assertRaises(SystemExit):
                    RELEASE.validate_update_settings(dict(self.info, SUPublicEDKey=value))


class ReleasePublicationTests(unittest.TestCase):
    def publish(self, corrupt_public_download=None):
        self.events = []
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            archive = output / "ThoughtStream-0.9.0-33-Apple-Silicon.zip"
            archive.write_bytes(b"signed update archive")
            dmg = output / "ThoughtStream.dmg"
            dmg.write_bytes(b"notarized installer")
            feed = output / "appcast.xml"
            feed.write_bytes(b"signed feed")

            def run(*command, **kwargs):
                if command[:3] == ("gh", "release", "download"):
                    verification = output / "Upload-Verification"
                    verification.mkdir()
                    (verification / archive.name).write_bytes(archive.read_bytes())
                if command[:4] == ("gh", "api", "--method", "PUT"):
                    self.events.append("publish feed")

            def download(url, destination):
                if destination.name == dmg.name:
                    kind, source = "installer", dmg
                elif destination.name.startswith("Public-"):
                    kind, source = "update", archive
                else:
                    kind, source = "feed", feed
                destination.write_bytes(b"corrupted" if kind == corrupt_public_download else source.read_bytes())
                self.events.append("download " + kind)

            with patch.object(RELEASE, "run", run), patch.object(RELEASE, "download", download):
                return RELEASE.publish(output, archive, feed, "v0.9.0-b33", "0.9.0", "33", "old-feed-sha", output, dmg)

    def test_feed_is_published_after_both_public_downloads_are_verified(self):
        self.publish()
        self.assertEqual(self.events, ["download installer", "download update", "publish feed", "download feed"])

    def test_failed_public_download_never_publishes_feed(self):
        for kind in ("installer", "update"):
            with self.subTest(kind=kind):
                with self.assertRaises(SystemExit):
                    self.publish(corrupt_public_download=kind)
                self.assertNotIn("publish feed", self.events)


if __name__ == "__main__":
    unittest.main()
