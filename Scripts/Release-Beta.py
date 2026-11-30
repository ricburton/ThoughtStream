#!/usr/bin/env python3
"""Prepare, Developer ID sign, notarize, and optionally publish a ThoughtStream beta.

Never installs or launches ThoughtStream. Private signing keys stay in Keychain.
"""
import argparse
import base64
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
import zipfile

ROOT = Path(__file__).resolve().parent.parent
SPARKLE_VERSION = "2.10.1"
SPARKLE_SHA256 = "1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
KEY_ACCOUNT = "ThoughtStream"
REPOSITORY = "ricburton/thoughtstream-releases"
# People download the disk image from the main repository's Releases page.
# REPOSITORY above only hosts the signed update feed and the ZIP that installed
# copies update from; its README is a fixed pointer and is not rewritten here.
DOWNLOAD_REPOSITORY = "ricburton/ThoughtStream"
DMG_NAME = "ThoughtStream.dmg"
NOTARYTOOL = [os.environ["THOUGHTSTREAM_NOTARYTOOL"]] if os.environ.get("THOUGHTSTREAM_NOTARYTOOL") else ["xcrun", "notarytool"]


def run(*command, **kwargs):
    return subprocess.run([str(part) for part in command], check=True, **kwargs)


def capture(*command):
    return run(*command, capture_output=True, text=True).stdout.strip()


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def save(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n")


def validate_update_settings(info):
    """Reject releases that disable signed updates or enable system profiling."""
    expected = {
        "SUFeedURL": f"https://raw.githubusercontent.com/{REPOSITORY}/main/appcast.xml",
        "SUEnableAutomaticChecks": True,
        "SUEnableSystemProfiling": False,
        "SUAllowsAutomaticUpdates": False,
        "SUAutomaticallyUpdate": False,
        "SURequireSignedFeed": True,
        "SUVerifyUpdateBeforeExtraction": True,
    }
    for key, value in expected.items():
        actual = info.get(key)
        if type(actual) is not type(value) or actual != value:
            raise SystemExit(f"Invalid update setting {key}: expected {value!r}, got {actual!r}")
    try:
        public_key = base64.b64decode(info.get("SUPublicEDKey", ""), validate=True)
    except (ValueError, TypeError):
        public_key = b""
    if len(public_key) != 32:
        raise SystemExit("SUPublicEDKey must be a valid 32-byte Ed25519 public key")


def download(url, destination):
    run("curl", "--fail", "--location", "--silent", "--show-error", "--connect-timeout", "20",
        "--max-time", "600", "--retry", "2", "--proto", "=https", url, "-o", destination)


def sparkle_tools():
    tools = Path.home() / "Library/Caches/ThoughtStream-Release-Tools"
    tools.mkdir(parents=True, exist_ok=True)
    archive = tools / f"Sparkle-{SPARKLE_VERSION}.tar.xz"
    if not archive.exists():
        download(f"https://github.com/sparkle-project/Sparkle/releases/download/{SPARKLE_VERSION}/{archive.name}", archive)
    if digest(archive) != SPARKLE_SHA256:
        raise SystemExit("Sparkle release tools checksum mismatch")
    # Always extract the verified tools instead of trusting an old executable.
    run("tar", "-xJf", archive, "-C", tools)
    return tools / "bin"


def entitlements(path):
    result = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(path)], capture_output=True)
    data = result.stdout
    start = data.find(b"<?xml")
    if start >= 0:
        try:
            return plistlib.loads(data[start:])
        except plistlib.InvalidFileException:
            pass
    return {}


def sign_app(app, identity, work):
    # Sign nested Mach-O files and code bundles from the inside out. --deep is
    # for verification only; it isn't a substitute for signing each helper.
    magic = {b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}
    targets = []
    for path in app.rglob("*"):
        if path.is_symlink():
            continue
        if path.is_dir() and path.suffix in {".app", ".xpc", ".framework"}:
            targets.append(path)
        elif path.is_file():
            with path.open("rb") as stream:
                if stream.read(4) in magic:
                    targets.append(path)
    run("xattr", "-cr", app)
    for index, path in enumerate(sorted(targets, key=lambda p: (-len(p.parts), str(p))) + [app]):
        settings = entitlements(path)
        if path.name in {"node", "codex-code-mode-host"}:
            settings["com.apple.security.cs.allow-jit"] = True
        command = ["codesign", "--force", "--sign", identity, "--options", "runtime", "--timestamp"]
        if settings:
            file = work / f"entitlements-{index}.plist"
            file.write_bytes(plistlib.dumps(settings))
            command.extend(["--entitlements", str(file)])
        run(*command, path)
    run("codesign", "--verify", "--deep", "--strict", app)


def notarize(app, profile, work):
    payload = work / "Notarization.zip"
    run("ditto", "-c", "-k", "--keepParent", "--norsrc", "--noextattr", app, payload)
    result = subprocess.run([*NOTARYTOOL, "submit", str(payload), "--keychain-profile", profile,
                             "--wait", "--no-progress", "--output-format", "json"], capture_output=True, text=True)
    (work / "notarization-result.json").write_text(result.stdout)
    if result.stderr:
        (work / "notarization-stderr.log").write_text(result.stderr)
        print(f"Notarization client diagnostics saved under {work}", file=sys.stderr, flush=True)
    try:
        receipt = json.loads(result.stdout)
    except json.JSONDecodeError:
        if "No Keychain password item found" in result.stderr:
            raise SystemExit(f"Configure Keychain profile {profile!r}; see Scripts/RELEASING.md.")
        reason = f"crashed with signal {-result.returncode}" if result.returncode < 0 else f"failed with exit code {result.returncode}"
        raise SystemExit(f"Notarization client {reason} without a receipt. Nothing was published. Check the saved diagnostics and Apple submission status before retrying: {work}")
    if result.returncode or receipt.get("status") != "Accepted":
        if receipt.get("id"):
            log = subprocess.run([*NOTARYTOOL, "log", receipt["id"], "--keychain-profile", profile], capture_output=True, text=True)
            (work / "notarization-log.json").write_text(log.stdout)
        raise SystemExit(f"Notarization not accepted: {receipt}. Nothing was published. Logs: {work}")
    run("xcrun", "stapler", "staple", app)
    run("xcrun", "stapler", "validate", app)
    run("codesign", "--verify", "--deep", "--strict", app)
    run("spctl", "--assess", "--type", "execute", "--verbose=2", app)
    return receipt


def make_dmg(app, identity, profile, work):
    """Signed, notarized and stapled disk image: the download people install from.

    It is kept out of the appcast output folder so generate_appcast only ever
    sees the app ZIP that Sparkle updates from.
    """
    staging = work / "Disk-Image"
    if staging.exists():
        run("rm", "-rf", staging)
    staging.mkdir()
    run("ditto", app, staging / app.name)
    os.symlink("/Applications", staging / "Applications")
    dmg = work / DMG_NAME
    run("hdiutil", "create", "-volname", "ThoughtStream Beta", "-srcfolder", staging,
        "-format", "UDZO", "-fs", "HFS+", "-ov", "-quiet", dmg)
    run("codesign", "--force", "--sign", identity, "--timestamp", dmg)
    result = subprocess.run([*NOTARYTOOL, "submit", str(dmg), "--keychain-profile", profile,
                             "--wait", "--no-progress", "--output-format", "json"], capture_output=True, text=True)
    (work / "dmg-notarization-result.json").write_text(result.stdout)
    if result.stderr:
        (work / "dmg-notarization-stderr.log").write_text(result.stderr)
    try:
        receipt = json.loads(result.stdout)
    except json.JSONDecodeError:
        raise SystemExit(f"Disk image notarization produced no receipt. Check Apple submission status before retrying: {work}")
    if result.returncode or receipt.get("status") != "Accepted":
        raise SystemExit(f"Disk image notarization not accepted: {receipt}. Logs: {work}")
    run("xcrun", "stapler", "staple", dmg)
    run("xcrun", "stapler", "validate", dmg)
    run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature", "--verbose=2", dmg)
    return dmg


def existing_feed():
    result = subprocess.run(["gh", "api", f"repos/{REPOSITORY}/contents/appcast.xml"], capture_output=True, text=True)
    if result.returncode:
        # A missing file is valid for the first release. Authentication and
        # connectivity failures must never discard an existing release history.
        if "(HTTP 404)" in result.stderr:
            return None, None
        raise SystemExit(result.stderr)
    data = json.loads(result.stdout)
    return base64.b64decode(data["content"]), data["sha"]


def publish(output, archive, appcast, tag, version, build, previous_sha, tools, dmg, notes_file=None):
    supplied_notes = notes_file.read_bytes() if notes_file is not None else None
    notes = output / "release-notes.md"
    if supplied_notes is not None:
        notes.write_bytes(supplied_notes)
    else:
        notes.write_text(f"""ThoughtStream {version} beta (build {build})

ThoughtStream is a native Mac workspace for coding agents. Open a project folder and follow commands, edits, and replies in one feed. Keep several chats open side by side while you work.

For Apple Silicon Macs running macOS 14 or later.

1. [Download {dmg.name}](https://github.com/{DOWNLOAD_REPOSITORY}/releases/download/{tag}/{dmg.name}) and open it.
2. Drag **ThoughtStream Beta** to **Applications**, then open it.
3. Open **ThoughtStream → Settings → Accounts** and connect local Codex or Claude, or enter your provider API key.

This beta is Developer ID signed and notarized by Apple. It includes Codex and the offline tools.
Updates are available through **ThoughtStream → Check for Updates…** and always require approval.
Previous personal builds need this one manual installation to enable future in-app updates.

Report problems at https://github.com/{DOWNLOAD_REPOSITORY}/issues. Avoid including private conversations or credentials.
""")
    run("gh", "release", "create", tag, archive, output / "SHA256SUMS.txt", output / "build-manifest.json",
        "--repo", REPOSITORY, "--draft", "--prerelease", "--title", f"ThoughtStream {version} Beta ({build})",
        "--notes-file", notes)
    # Validate uploaded bytes while this is still a draft, before exposing the feed.
    verification = output / "Upload-Verification"
    run("gh", "release", "download", tag, "--repo", REPOSITORY, "--pattern", archive.name, "--dir", verification)
    uploaded = verification / archive.name
    if digest(uploaded) != digest(archive):
        raise SystemExit("Uploaded archive checksum mismatch; release remains a draft")
    run("gh", "release", "edit", tag, "--repo", REPOSITORY, "--draft=false")
    # The download people use: only the disk image, on the main repository,
    # marked latest so releases/latest/download/ThoughtStream.dmg always works.
    download_notes = output / "download-notes.md"
    if supplied_notes is not None:
        download_notes.write_bytes(supplied_notes)
    else:
        download_notes.write_text(f"""**[Download ThoughtStream for Mac](https://github.com/{DOWNLOAD_REPOSITORY}/releases/download/{tag}/{dmg.name})**

Open the disk image, drag **ThoughtStream Beta** to **Applications**, then open it.

ThoughtStream is a native Mac workspace for coding agents, with saved conversations and side-by-side chats.

For Apple Silicon Macs running macOS 14 or later. Signed and notarized by Apple. Later betas arrive through **ThoughtStream → Check for Updates…** and always ask before installing.
""")
    run("gh", "release", "create", tag, dmg, "--repo", DOWNLOAD_REPOSITORY, "--latest",
        "--title", f"ThoughtStream {version} Beta ({build})", "--notes-file", download_notes)
    public_dmg = verification / dmg.name
    download(f"https://github.com/{DOWNLOAD_REPOSITORY}/releases/latest/download/{dmg.name}", public_dmg)
    if digest(public_dmg) != digest(dmg):
        raise SystemExit("Public disk image checksum mismatch")
    # Check the unauthenticated download paths used by beta testers and Sparkle.
    public_archive = verification / ("Public-" + archive.name)
    download(f"https://github.com/{REPOSITORY}/releases/download/{tag}/{archive.name}", public_archive)
    if digest(public_archive) != digest(archive):
        raise SystemExit("Public download checksum mismatch")
    # Expose the update only after both public installation paths are verified.
    update = {"message": f"Publish ThoughtStream {version} beta ({build}) update feed",
              "content": base64.b64encode(appcast.read_bytes()).decode(), "branch": "main"}
    if previous_sha:
        update["sha"] = previous_sha
    request = output / "feed-publish-request.json"
    save(request, update)
    run("gh", "api", "--method", "PUT", f"repos/{REPOSITORY}/contents/appcast.xml", "--input", request,
        "--jq", ".commit.html_url")
    public_feed = verification / "appcast.xml"
    download(f"https://raw.githubusercontent.com/{REPOSITORY}/main/appcast.xml?build={build}", public_feed)
    run(tools / "sign_update", "--account", KEY_ACCOUNT, "--verify", public_feed)
    if public_feed.read_bytes() != appcast.read_bytes():
        raise SystemExit("Published feed differs from the signed local feed")
    return f"https://github.com/{DOWNLOAD_REPOSITORY}/releases/tag/{tag}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work-dir", type=Path)
    parser.add_argument("--output-dir", type=Path,
                        help="Write final release artifacts to this new directory instead of a dated directory in Downloads")
    parser.add_argument("--notes-file", type=Path,
                        help="Use this Markdown file unchanged for both GitHub release bodies")
    parser.add_argument("--prepare-only", action="store_true", help="Compile and assemble without requiring Apple credentials")
    parser.add_argument("--identity", help="Developer ID Application identity; auto-detected if exactly one is installed")
    parser.add_argument("--notary-profile", default="ThoughtStream-Notary")
    parser.add_argument("--publish", action="store_true", help="Publish verified artifacts and signed feed to the beta release repository")
    args = parser.parse_args()
    if args.notes_file is not None:
        args.notes_file = args.notes_file.expanduser().resolve()
        if not args.notes_file.is_file():
            parser.error("--notes-file must be an existing Markdown file")
    stamp = datetime.now(timezone.utc).strftime("%Y-%m-%d-%H%M%S")
    work = args.work_dir or Path.home() / "Library/Caches/ThoughtStream-Distribution" / f"beta-{stamp}"
    work.mkdir(parents=True, exist_ok=True)
    print(f"Release work directory (retained): {work}", flush=True)
    prepared = work / "Prepared"
    app = prepared / "ThoughtStream Install/ThoughtStream Beta.app"
    if not (work / "prepared.json").exists():
        if prepared.exists():
            raise SystemExit(f"Incomplete preparation at {prepared}; retain it for diagnosis and use a new --work-dir")
        run("python3", ROOT / "Scripts/Package-For-Friend.py", "--work-dir", work / "Build", "--output-dir", prepared, "--no-archive")
        save(work / "prepared.json", {"app": str(app), "created_utc": stamp})
    # Resume packages assembled before the beta bundle was renamed.
    legacy_app = app.with_name("ThoughtStream.app")
    if not app.exists() and legacy_app.exists():
        legacy_app.rename(app)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    validate_update_settings(info)
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    if args.prepare_only:
        print(f"Prepared {version} ({build}): {app}\nResume with the same --work-dir after Developer ID and notarization credentials are configured.", flush=True)
        return
    identities = capture("security", "find-identity", "-v", "-p", "codesigning")
    valid = re.findall(r'([A-F0-9]{40}) "(Developer ID Application:[^"]+)"', identities)
    if args.identity:
        matches = [value for value, name in valid if args.identity in {value, name}]
    else:
        matches = [value for value, name in valid]
    if len(matches) != 1:
        raise SystemExit("Install a Developer ID Application certificate with its private key, then pass --identity if more than one exists. Prepared app retained.")
    tools = sparkle_tools()
    if capture(tools / "generate_keys", "--account", KEY_ACCOUNT, "-p") != info["SUPublicEDKey"]:
        raise SystemExit("The Keychain update key does not match this app's public key. Nothing was signed or published.")
    sign_app(app, matches[0], work)
    resources = app / "Contents/Resources"
    run(resources / "codex/bin/codex", "--version")
    run(resources / "CodeAnalysis/node", resources / "CodeAnalysis/analyze-code.cjs",
        input='{"source":"const x=1;","language":"javascript"}', text=True)
    receipt = notarize(app, args.notary_profile, work)
    output = (args.output_dir.expanduser().resolve() if args.output_dir is not None
              else Path.home() / "Downloads" / f"ThoughtStream-Beta-{version}-{build}-{stamp}")
    output.mkdir(parents=True, exist_ok=False)
    archive = output / f"ThoughtStream-{version}-{build}-Apple-Silicon.zip"
    # Sparkle's ZIP contains only the app, preserving symlinks and permissions.
    run("ditto", "-c", "-k", "--keepParent", "--norsrc", "--noextattr", "--zlibCompressionLevel", "9", app, archive)
    with zipfile.ZipFile(archive) as stream:
        if stream.testzip() is not None:
            raise SystemExit("Archive integrity check failed")
    dmg = make_dmg(app, matches[0], args.notary_profile, work)
    (output / "SHA256SUMS.txt").write_text(f"{digest(archive)}  {archive.name}\n{digest(dmg)}  {dmg.name}\n")
    manifest = json.loads((prepared / "build-manifest.json").read_text())
    manifest.update({"notarized": True, "notarization": receipt, "binary_sha256": digest(app / "Contents/MacOS/ThoughtStream"),
                     "archive_sha256": digest(archive), "dmg_sha256": digest(dmg), "sparkle_version": SPARKLE_VERSION, "signing_identity": matches[0]})
    save(output / "build-manifest.json", manifest)
    tag = f"v{version}-b{build}"
    previous, previous_sha = existing_feed()
    appcast = output / "appcast.xml"
    if previous:
        appcast.write_bytes(previous)
        run(tools / "sign_update", "--account", KEY_ACCOUNT, "--verify", appcast)
    (output / (archive.stem + ".html")).write_text(f"<h2>ThoughtStream {version} Beta</h2><p>Build {build}. Signed and notarized Mac beta with secure in-app updates.</p>")
    run(tools / "generate_appcast", "--account", KEY_ACCOUNT, "--channel", "beta", "--maximum-deltas", "0",
        "--download-url-prefix", f"https://github.com/{REPOSITORY}/releases/download/{tag}/", "--embed-release-notes",
        "--link", f"https://github.com/{REPOSITORY}/releases/tag/{tag}", output)
    run(tools / "sign_update", "--account", KEY_ACCOUNT, "--verify", appcast)
    tree = ET.parse(appcast)
    namespace = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
    item = next(item for item in tree.findall("./channel/item") if item.findtext("sparkle:version", namespaces=namespace) == build)
    enclosure = item.find("enclosure")
    run(tools / "sign_update", "--account", KEY_ACCOUNT, "--verify", archive,
        enclosure.attrib["{http://www.andymatuschak.org/xml-namespaces/sparkle}edSignature"])
    release_url = publish(output, archive, appcast, tag, version, build, previous_sha, tools, dmg,
                          notes_file=args.notes_file) if args.publish else None
    save(work / "release-result.json", {"output": str(output), "archive": str(archive), "release_url": release_url,
                                       "notarized": True, "app_launched": False})
    print(f"\nRelease ready: {archive}\nPublished: {release_url or 'No; pass --publish when ready'}", flush=True)


if __name__ == "__main__":
    main()
