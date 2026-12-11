#!/usr/bin/env python3
"""Upload an exact iOS archive and finish its TestFlight distribution.

Uses Apple's public App Store Connect API. Authentication stays in memory;
the resumable JSON receipt records build identity and verified milestones only.
"""

import argparse
import base64
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request


ROOT = Path(__file__).resolve().parents[1]
API = "https://api.appstoreconnect.apple.com"
IN_REVIEW = {"WAITING_FOR_REVIEW", "IN_REVIEW"}


class ReleaseError(Exception):
    pass


class Pending(ReleaseError):
    """A resumable deadline, rather than a successful distribution."""


class APIError(ReleaseError):
    def __init__(self, status, message):
        super().__init__(f"App Store Connect HTTP {status}: {message}")
        self.status = status


def timestamp():
    return datetime.now(timezone.utc).isoformat()


def b64(value):
    return base64.urlsafe_b64encode(value).rstrip(b"=").decode()


def raw_ecdsa_signature(der):
    """Convert OpenSSL's DER ECDSA signature to the 64 bytes ES256 requires."""
    def field(offset, tag):
        if offset >= len(der) or der[offset] != tag:
            raise ReleaseError("OpenSSL returned an invalid ES256 signature.")
        length = der[offset + 1]
        start = offset + 2
        if length & 128:
            count = length & 127
            length = int.from_bytes(der[start:start + count], "big")
            start += count
        return der[start:start + length], start + length

    body, end = field(0, 0x30)
    if end != len(der):
        raise ReleaseError("OpenSSL returned an invalid ES256 signature.")
    offset = len(der) - len(body)
    first, offset = field(offset, 0x02)
    second, offset = field(offset, 0x02)
    if offset != len(der):
        raise ReleaseError("OpenSSL returned an invalid ES256 signature.")
    parts = [part.lstrip(b"\0") for part in (first, second)]
    if any(len(part) > 32 for part in parts):
        raise ReleaseError("The App Store Connect key must use the ES256 curve.")
    return b"".join(part.rjust(32, b"\0") for part in parts)


class Credentials:
    def __init__(self, args):
        self.key_id = args.key_id or os.getenv("ASC_KEY_ID")
        self.issuer_id = args.issuer_id or os.getenv("ASC_ISSUER_ID")
        key_path = args.key_path or os.getenv("ASC_KEY_PATH")
        self.key_path = Path(key_path).expanduser().resolve() if key_path else None
        self.supplied_token = os.getenv("ASC_JWT")
        self.cached_token = None
        self.expires = 0
        if not self.supplied_token and not (self.key_id and self.issuer_id and self.key_path):
            raise ReleaseError("Set ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH (a .p8 file), or ASC_JWT for API-only commands.")

    def token(self):
        if self.supplied_token:
            return self.supplied_token
        now = int(time.time())
        if self.cached_token and now < self.expires - 60:
            return self.cached_token
        self.expires = now + 900
        header = b64(json.dumps({"alg": "ES256", "kid": self.key_id, "typ": "JWT"}, separators=(",", ":")).encode())
        payload = b64(json.dumps({"iss": self.issuer_id, "iat": now, "exp": self.expires, "aud": "appstoreconnect-v1"}, separators=(",", ":")).encode())
        signing_input = (header + "." + payload).encode()
        result = subprocess.run(["openssl", "dgst", "-sha256", "-sign", str(self.key_path)], input=signing_input, capture_output=True)
        if result.returncode:
            raise ReleaseError("Could not sign the App Store Connect token. Check the .p8 key path and OpenSSL installation.")
        self.cached_token = header + "." + payload + "." + b64(raw_ecdsa_signature(result.stdout))
        return self.cached_token

    def xcode_arguments(self):
        if not (self.key_id and self.issuer_id and self.key_path):
            raise ReleaseError("Uploading requires ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH; ASC_JWT alone only supports finalization/status.")
        return ["-authenticationKeyPath", str(self.key_path), "-authenticationKeyID", self.key_id,
                "-authenticationKeyIssuerID", self.issuer_id]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, message, headers, newurl):
        return None


class AppleAPI:
    def __init__(self, credentials):
        self.credentials = credentials
        self.opener = urllib.request.build_opener(NoRedirect)

    def request(self, method, path, data=None, params=None):
        url = urllib.parse.urljoin(API, path)
        if urllib.parse.urlsplit(url).netloc != "api.appstoreconnect.apple.com" or not url.startswith(API + "/v1/"):
            raise ReleaseError("Refusing an App Store Connect request to an unexpected URL.")
        if params:
            url += "?" + urllib.parse.urlencode(params)
        token = self.credentials.token()
        request = urllib.request.Request(url, method=method, data=None if data is None else json.dumps(data).encode(),
                                         headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
        try:
            with self.opener.open(request, timeout=30) as response:
                body = response.read()
        except urllib.error.HTTPError as error:
            try:
                errors = json.loads(error.read()).get("errors", [])
                detail = "; ".join(str(item.get("code", "")) + ": " + str(item.get("detail") or item.get("title", "")) for item in errors)
            except (ValueError, TypeError):
                detail = "Request rejected."
            raise APIError(error.code, detail.replace(token, "[REDACTED]")[:1200]) from None
        except (urllib.error.URLError, TimeoutError):
            raise ReleaseError("App Store Connect could not be reached. Resume with the saved receipt; no upload will be repeated.") from None
        try:
            return json.loads(body) if body else {}
        except ValueError:
            raise ReleaseError("App Store Connect returned an unreadable response. Resume to verify the action's outcome.") from None

    def collection(self, path, params=None):
        data, included, seen = [], [], set()
        while path:
            if path in seen:
                raise ReleaseError("App Store Connect repeated a pagination link.")
            seen.add(path)
            response = self.request("GET", path, params=params)
            data.extend(response.get("data", []))
            included.extend(response.get("included", []))
            path = response.get("links", {}).get("next")
            params = None
        return {"data": data, "included": included}


def related(document, resource, relation):
    link = resource.get("relationships", {}).get(relation, {}).get("data")
    if not isinstance(link, dict):
        return None
    return next((item for item in document.get("included", []) if item["type"] == link["type"] and item["id"] == link["id"]), None)


def archive_identity(archive):
    archive = Path(archive).expanduser().resolve()
    apps = list((archive / "Products" / "Applications").glob("*.app"))
    if len(apps) != 1:
        raise ReleaseError("The archive must contain exactly one top-level iOS app.")
    with (apps[0] / "Info.plist").open("rb") as source:
        info = plistlib.load(source)
    if info.get("CFBundleSupportedPlatforms") != ["iPhoneOS"]:
        raise ReleaseError("The archive is not an iOS device archive.")
    identity = {"bundle_id": info.get("CFBundleIdentifier"), "version": info.get("CFBundleShortVersionString"),
                "build_number": info.get("CFBundleVersion"), "platform": "IOS"}
    if not all(identity.values()):
        raise ReleaseError("The archive is missing its bundle ID, version, or build number.")
    return identity


SNAPSHOT_IGNORES = {"xcuserdata", ".DS_Store", "DerivedData"}


def snapshot_hashes(root):
    files = sorted(path for path in root.rglob("*") if path.is_file()
                   and not SNAPSHOT_IGNORES.intersection(path.relative_to(root).parts))
    return {str(path.relative_to(root)): hashlib.sha256(path.read_bytes()).hexdigest() for path in files}


def snapshot_ios_source(source, destination, attempts=3, pause=time.sleep):
    """Require the source and copied tree to match before archiving a release."""
    if destination.exists():
        raise ReleaseError("The iOS snapshot destination already exists; choose a new release work directory.")
    for attempt in range(attempts):
        if destination.exists():
            shutil.rmtree(destination)
        try:
            before = snapshot_hashes(source)
            shutil.copytree(source, destination, ignore=shutil.ignore_patterns(*SNAPSHOT_IGNORES))
            if before == snapshot_hashes(source) == snapshot_hashes(destination):
                return {"verified_at": timestamp(), "sha256": before}
        except FileNotFoundError:
            # A concurrent edit can replace or remove a file while it is copied.
            pass
        if attempt + 1 < attempts:
            pause(0.5)
    raise ReleaseError("iOS source changed during snapshot verification. Nothing was archived or uploaded; retry with a new work directory.")


class Finalizer:
    def __init__(self, api, receipt, path, timeout=1800, interval=15, clock=time.monotonic, sleep=time.sleep):
        self.api, self.receipt, self.path = api, receipt, Path(path)
        self.clock, self.sleep = clock, sleep
        self.deadline, self.interval = clock() + timeout, interval

    def save(self, **updates):
        self.receipt.update(updates, updated_at=timestamp())
        self.path.parent.mkdir(parents=True, exist_ok=True)
        descriptor, temporary = tempfile.mkstemp(prefix=".testflight-", dir=self.path.parent)
        try:
            with os.fdopen(descriptor, "w") as output:
                json.dump(self.receipt, output, indent=2)
                output.write("\n")
            os.replace(temporary, self.path)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)

    def wait(self, message):
        self.save(outcome="pending", detail=message)
        print(message, flush=True)
        remaining = self.deadline - self.clock()
        if remaining <= 0:
            raise Pending(message + " Resume with --resume " + str(self.path))
        self.sleep(min(self.interval, remaining))

    def app_and_group(self):
        identity = self.receipt["identity"]
        apps = self.api.collection("/v1/apps", {"filter[bundleId]": identity["bundle_id"], "limit": 200})["data"]
        apps = [app for app in apps if app.get("attributes", {}).get("bundleId") == identity["bundle_id"]]
        if len(apps) != 1:
            raise ReleaseError("Expected exactly one App Store Connect app for " + identity["bundle_id"])
        app_id = apps[0]["id"]
        groups = self.api.collection(f"/v1/apps/{app_id}/betaGroups", {"limit": 200})["data"]
        selector = self.receipt["group"]
        saved_id = self.receipt.get("group_id")
        if saved_id:
            groups = [group for group in groups if group["id"] == saved_id]
        else:
            groups = [group for group in groups if group["id"] == selector or group.get("attributes", {}).get("name") == selector]
        if len(groups) != 1:
            raise ReleaseError("Expected exactly one beta group named or identified by " + (saved_id or selector))
        group = groups[0]
        if not isinstance(group.get("attributes", {}).get("isInternalGroup"), bool):
            raise ReleaseError("App Store Connect did not identify whether the beta group is internal.")
        self.save(app_id=app_id, group_id=group["id"], group_name=group["attributes"]["name"],
                  internal_group=group["attributes"]["isInternalGroup"])
        return app_id, group

    def matching_build(self, app_id):
        identity = self.receipt["identity"]
        document = self.api.collection("/v1/builds", {"filter[app]": app_id, "filter[version]": identity["build_number"],
                                     "include": "preReleaseVersion", "limit": 200})
        matches = []
        for build in document["data"]:
            version = related(document, build, "preReleaseVersion")
            if version and version["attributes"].get("version") == identity["version"] and version["attributes"].get("platform") == identity["platform"]:
                if build["attributes"].get("version") == identity["build_number"]:
                    matches.append(build)
        if len(matches) > 1:
            raise ReleaseError("More than one build matches the exact app, version, build number, and platform.")
        return matches[0] if matches else None

    def state(self, build_id):
        document = self.api.request("GET", f"/v1/builds/{build_id}", params={"include": "preReleaseVersion,buildBetaDetail,betaAppReviewSubmission"})
        build = document["data"]
        detail = related(document, build, "buildBetaDetail")
        review = related(document, build, "betaAppReviewSubmission")
        self.save(build_id=build_id, processing_state=build["attributes"].get("processingState"),
                  internal_state=(detail or {}).get("attributes", {}).get("internalBuildState"),
                  external_state=(detail or {}).get("attributes", {}).get("externalBuildState"),
                  auto_notify_enabled=(detail or {}).get("attributes", {}).get("autoNotifyEnabled"),
                  review_state=(review or {}).get("attributes", {}).get("betaReviewState"),
                  review_id=(review or {}).get("id"))
        return build, detail, review

    def assigned(self, build_id, group_id):
        groups = self.api.collection(f"/v1/builds/{build_id}/relationships/betaGroups", {"limit": 200})["data"]
        return any(group["id"] == group_id for group in groups)

    def mutate_once(self, action, path, data):
        pending = self.receipt.setdefault("pending_actions", {})
        if action in pending:
            return
        pending[action] = timestamp()
        self.save()
        try:
            self.api.request("POST", path, data=data)
        except APIError as error:
            # A rejected request has a known outcome. Network errors and 5xx
            # retain the pending marker so resume verifies before resubmitting.
            if 400 <= error.status < 500:
                pending.pop(action, None)
                self.save()
            raise

    def confirm(self, action):
        self.receipt.setdefault("pending_actions", {}).pop(action, None)
        self.save()

    def notes(self, build_id):
        notes = self.receipt.get("whats_new")
        if not notes:
            return True
        locale = self.receipt.get("locale", "en-US")
        entries = self.api.collection(f"/v1/builds/{build_id}/betaBuildLocalizations", {"limit": 200})["data"]
        existing = [entry for entry in entries if entry["attributes"].get("locale") == locale]
        if len(existing) > 1:
            raise ReleaseError("Duplicate TestFlight localizations for " + locale)
        if existing:
            entry = existing[0]
            if entry["attributes"].get("whatsNew") == notes:
                self.confirm("notes")
                self.save(notes_verified_at=timestamp())
                return True
            self.api.request("PATCH", "/v1/betaBuildLocalizations/" + entry["id"], data={"data": {
                "type": "betaBuildLocalizations", "id": entry["id"], "attributes": {"whatsNew": notes}}})
        else:
            self.mutate_once("notes", "/v1/betaBuildLocalizations", {"data": {"type": "betaBuildLocalizations",
                "attributes": {"locale": locale, "whatsNew": notes},
                "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}})
        return False

    def review_metadata(self, app_id):
        localizations = self.api.collection(f"/v1/apps/{app_id}/betaAppLocalizations", {"limit": 200})["data"]
        if not localizations or any(not entry.get("attributes", {}).get("description", "").strip() for entry in localizations):
            raise ReleaseError("Complete every TestFlight app description in App Store Connect before submitting beta review.")

    def review_slot_busy(self, app_id, target_id):
        identity = self.receipt["identity"]
        document = self.api.collection("/v1/builds", {"filter[app]": app_id,
            "include": "preReleaseVersion,betaAppReviewSubmission", "limit": 200})
        for build in document["data"]:
            if build["id"] == target_id:
                continue
            version, review = related(document, build, "preReleaseVersion"), related(document, build, "betaAppReviewSubmission")
            if version and review and version["attributes"].get("version") == identity["version"] and version["attributes"].get("platform") == identity["platform"]:
                if review.get("attributes", {}).get("betaReviewState") in IN_REVIEW:
                    return build["attributes"].get("version", build["id"])
        return None

    def finish(self, outcome, message):
        self.save(outcome=outcome, detail=message, verified_at=timestamp())
        print(message, flush=True)
        return self.receipt

    def run(self, inspect_only=False):
        app_id, group = self.app_and_group()
        internal, group_id = group["attributes"]["isInternalGroup"], group["id"]
        while True:
            match = self.matching_build(app_id)
            if match is None:
                self.save(build_id=None, group_assigned=None, processing_state=None, internal_state=None,
                          external_state=None, review_state=None, review_id=None, auto_notify_enabled=None)
                if inspect_only:
                    return self.finish("not_found", "The exact build has not appeared in App Store Connect.")
                self.wait("Waiting for the exact uploaded build to appear…")
                continue
            build_id = match["id"]
            build, detail, review = self.state(build_id)
            attributes = build["attributes"]
            assigned = self.assigned(build_id, group_id)
            self.save(group_assigned=assigned)
            if inspect_only:
                return self.finish("inspected", "Read-only App Store Connect state saved.")
            if attributes.get("expired"):
                raise ReleaseError("The selected build has expired; upload a new build number.")
            processing = attributes.get("processingState")
            if processing in {"FAILED", "INVALID"}:
                raise ReleaseError("Apple rejected processing of this build: " + processing)
            if processing != "VALID" or detail is None:
                self.wait("Waiting for Apple to finish processing this build…")
                continue
            state = detail["attributes"].get("internalBuildState" if internal else "externalBuildState", "")
            if any(marker in state for marker in ("EXPIRED", "REJECTED", "PROCESSING_EXCEPTION", "MISSING_EXPORT_COMPLIANCE")):
                raise ReleaseError("TestFlight needs attention before distribution: " + state)
            if not internal and attributes.get("buildAudienceType") == "INTERNAL_ONLY":
                raise ReleaseError("This archive was uploaded for internal testing only and cannot go to an external group.")
            if not self.notes(build_id):
                self.wait("Verifying the build's What to Test notes…")
                continue
            if not assigned:
                self.mutate_once("assign_group", f"/v1/betaGroups/{group_id}/relationships/builds",
                                 {"data": [{"type": "builds", "id": build_id}]})
                self.wait("Verifying the build is assigned to " + group["attributes"]["name"] + "…")
                continue
            self.confirm("assign_group")
            if state == "IN_BETA_TESTING":
                self.confirm("notify_testers")
                if not internal:
                    self.confirm("submit_review")
                return self.finish("testing", "Verified: this exact build is assigned to the group and available in TestFlight. Device installation has not been checked.")
            if internal:
                self.wait("Group assignment is confirmed; waiting for internal TestFlight availability…")
                continue
            policy = self.receipt["policy"]
            if policy.get("notify_testers") and not detail["attributes"].get("autoNotifyEnabled"):
                self.api.request("PATCH", "/v1/buildBetaDetails/" + detail["id"], data={"data": {
                    "type": "buildBetaDetails", "id": detail["id"], "attributes": {"autoNotifyEnabled": True}}})
                self.wait("Verifying automatic tester notifications are enabled…")
                continue
            if policy.get("notify_testers"):
                self.save(auto_notify_verified_at=timestamp())
            review_state = (review or {}).get("attributes", {}).get("betaReviewState")
            if review_state == "REJECTED":
                raise ReleaseError("Apple rejected this beta build. Read its review feedback before uploading another build.")
            if review_state in IN_REVIEW:
                self.confirm("submit_review")
                if not policy.get("wait_for_testing"):
                    return self.finish("submitted", "Verified: assigned to the group and submitted for Beta App Review (" + review_state + "). Apple approval and tester availability are still pending.")
                self.wait("Beta App Review is " + review_state + "; waiting for tester availability…")
                continue
            if state == "READY_FOR_BETA_TESTING" or review_state == "APPROVED":
                self.confirm("submit_review")
                if policy.get("notify_testers"):
                    self.mutate_once("notify_testers", "/v1/buildBetaNotifications", {"data": {"type": "buildBetaNotifications",
                        "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}})
                    self.wait("Beta approval is confirmed; verifying distribution to assigned testers…")
                    continue
                if not policy.get("wait_for_testing"):
                    return self.finish("ready_to_test", "Verified: assigned to the group and approved for beta testing. Tester notification was not requested; availability is not yet confirmed.")
                self.wait("Approved, but not yet distributed to testers; notification is disabled…")
                continue
            if policy.get("review") == "never":
                if policy.get("wait_for_testing"):
                    self.wait("Review submission is disabled; waiting for external TestFlight availability…")
                    continue
                return self.finish("assigned", "Verified: assigned to the group. Beta App Review was not requested, so external tester availability is not confirmed.")
            if state != "READY_FOR_BETA_SUBMISSION":
                self.wait("Waiting for beta submission eligibility (" + (state or "unknown") + ")…")
                continue
            busy = self.review_slot_busy(app_id, build_id)
            if busy:
                self.wait("Build " + busy + " of this version is already in Beta App Review; waiting for its review slot…")
                continue
            self.review_metadata(app_id)
            self.mutate_once("submit_review", "/v1/betaAppReviewSubmissions", {"data": {"type": "betaAppReviewSubmissions",
                "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}})
            self.wait("Verifying that Apple received this build's beta review submission…")


def parser():
    result = argparse.ArgumentParser(description=__doc__)
    result.add_argument("command", choices=["release", "upload", "finalize", "status"])
    result.add_argument("--archive", type=Path, help="Existing device .xcarchive; upload always finalizes afterward")
    result.add_argument("--work-dir", type=Path, help="New release work directory (keeps source snapshot/archive/receipt)")
    result.add_argument("--resume", type=Path, help="Resume a receipt without repeating its upload")
    result.add_argument("--receipt", type=Path, help="Write a resumable result here")
    result.add_argument("--bundle-id", default=None)
    result.add_argument("--version")
    result.add_argument("--build-number")
    result.add_argument("--group", help="Existing group name or ID; default IP")
    result.add_argument("--review", choices=["auto", "never"], help="Auto submits only for external groups")
    result.add_argument("--notify-testers", action="store_true", default=None)
    result.add_argument("--wait-for-testing", action="store_true", default=None)
    result.add_argument("--whats-new-file", type=Path, help="UTF-8 What to Test notes")
    result.add_argument("--locale", default=None)
    result.add_argument("--timeout", type=float, default=1800)
    result.add_argument("--poll-interval", type=float, default=15)
    result.add_argument("--key-id")
    result.add_argument("--issuer-id")
    result.add_argument("--key-path", type=Path)
    result.add_argument("--team-id", default=os.getenv("ASC_TEAM_ID"))
    result.add_argument("--xcode-account", action="store_true",
                        help="Upload an archive via the signed-in Xcode account, then pause for API finalization")
    return result


def run_xcode(arguments, log):
    with log.open("w") as output:
        completed = subprocess.run(["xcodebuild", *arguments], stdout=output, stderr=subprocess.STDOUT)
    if completed.returncode:
        raise ReleaseError("Xcode failed; inspect " + str(log))


def main(argv=None):
    args = parser().parse_args(argv)
    if args.timeout < 0 or not 0 < args.poll_interval <= 60:
        raise ReleaseError("Timeout must be nonnegative and poll interval must be between 0 and 60 seconds.")
    if args.receipt and args.receipt.exists() and (not args.resume or args.receipt.resolve() != args.resume.resolve()):
        raise ReleaseError("The receipt already exists. Use --resume to preserve its upload history, or choose a new --receipt path.")
    if args.xcode_account:
        if args.command != "upload" or args.resume or not args.archive:
            raise ReleaseError("--xcode-account requires a new upload with --archive.")
        if not all((args.team_id, args.bundle_id, args.version, args.build_number, args.receipt)):
            raise ReleaseError("Xcode account uploads require --team-id, --bundle-id, --version, --build-number and --receipt.")
        api, xcode_arguments = None, []
    else:
        credentials = Credentials(args)
        xcode_arguments = credentials.xcode_arguments() if args.command in {"release", "upload"} and not args.resume else []
        api = AppleAPI(credentials)
    receipt = json.loads(args.resume.read_text()) if args.resume else {"schema_version": 1, "created_at": timestamp()}
    if args.resume and args.command == "release":
        raise ReleaseError("Resume with finalize, not release; a resume never builds or uploads again.")
    work = args.work_dir.expanduser().resolve() if args.work_dir else None
    if args.command == "release":
        if not args.build_number:
            raise ReleaseError("release requires an explicit new --build-number.")
        if work and work.exists():
            raise ReleaseError("A new release needs a new work directory; use finalize --resume for existing work.")
        work = work or Path(tempfile.mkdtemp(prefix="thoughtstream-ios-release-"))
        work.mkdir(parents=True, exist_ok=True)
        source = work / "Source"
        snapshot = snapshot_ios_source(ROOT / "iOS", source)
        (work / "source-manifest.json").write_text(json.dumps(snapshot, indent=2) + "\n")
        receipt["source_snapshot"] = snapshot
        args.archive = work / "ThoughtStream.xcarchive"
        print("Building isolated iOS release in " + str(work), flush=True)
        command = ["-project", str(source / "ThoughtStream.xcodeproj"), "-scheme", "ThoughtStream", "-configuration", "Release",
                   "-destination", "generic/platform=iOS", "-archivePath", str(args.archive), "-derivedDataPath", str(work / "DerivedData"),
                   "-allowProvisioningUpdates", *xcode_arguments, "CURRENT_PROJECT_VERSION=" + args.build_number]
        if args.version:
            command.append("MARKETING_VERSION=" + args.version)
        command.append("archive")
        run_xcode(command, work / "archive.log")
    if args.archive:
        identity = archive_identity(args.archive)
    elif args.resume:
        identity = receipt["identity"]
    elif args.command in {"status", "finalize"} and args.version and args.build_number:
        identity = {"bundle_id": args.bundle_id or "app.thoughtstream.mobile", "version": args.version,
                    "build_number": args.build_number, "platform": "IOS"}
    else:
        raise ReleaseError("Supply --archive, --resume, or an exact --version and --build-number.")
    for flag, key in ((args.bundle_id, "bundle_id"), (args.version, "version"), (args.build_number, "build_number")):
        if flag and flag != identity[key]:
            raise ReleaseError("The requested build identity does not match the archive or receipt.")
    if "identity" in receipt and receipt["identity"] != identity:
        raise ReleaseError("The archive does not match the receipt's exact build identity.")
    pending = receipt.get("pending_actions", {})
    group_changed = args.group and args.group not in {receipt.get("group", "IP"), receipt.get("group_id"), receipt.get("group_name")}
    if group_changed and "assign_group" in pending:
        raise ReleaseError("Verify the pending group assignment before changing --group on this receipt.")
    if args.locale and args.locale != receipt.get("locale", "en-US") and "notes" in pending:
        raise ReleaseError("Verify the pending What to Test notes before changing --locale on this receipt.")
    receipt["identity"] = identity
    if group_changed:
        for key in ("group_id", "group_name", "internal_group", "group_assigned"):
            receipt.pop(key, None)
    receipt["group"] = args.group or receipt.get("group", "IP")
    policy = receipt.setdefault("policy", {})
    for key, value, default in (("review", args.review, "auto"), ("notify_testers", args.notify_testers, False),
                                ("wait_for_testing", args.wait_for_testing, False)):
        policy[key] = value if value is not None else policy.get(key, default)
    receipt["locale"] = args.locale or receipt.get("locale", "en-US")
    if args.whats_new_file:
        receipt["whats_new"] = args.whats_new_file.read_text().strip()
        if not receipt["whats_new"]:
            raise ReleaseError("What to Test notes must not be empty.")
    path = args.receipt or args.resume or (work or Path(tempfile.mkdtemp(prefix="thoughtstream-testflight-"))) / "testflight.json"
    if path.exists() and (not args.resume or path.resolve() != args.resume.resolve()):
        raise ReleaseError("The receipt already exists. Use --resume to preserve its upload history, or choose a new --receipt path.")
    if args.xcode_account:
        # Without API access we cannot check Apple's build list. Reserve the
        # receipt exclusively so concurrent jobs cannot both start this upload.
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch(mode=0o600, exist_ok=False)
        receipt["upload_authentication"] = "xcode_account"
    finalizer = Finalizer(api, receipt, path, timeout=args.timeout, interval=args.poll_interval)
    finalizer.save()
    print("TestFlight receipt: " + str(path), flush=True)
    try:
        if args.command in {"release", "upload"} and not args.resume:
            if not args.archive:
                raise ReleaseError("upload requires --archive.")
            # Preflight credentials, app and group before uploading. The receipt
            # marks the attempt first: uncertain uploads are never repeated.
            if api is not None:
                finalizer.app_and_group()
                if finalizer.matching_build(receipt["app_id"]):
                    raise ReleaseError("This exact build already exists. Use finalize, not upload.")
            work = work or path.parent
            options = {"method": "app-store-connect", "destination": "upload", "signingStyle": "automatic",
                       "manageAppVersionAndBuildNumber": False, "uploadSymbols": True}
            if args.team_id:
                options["teamID"] = args.team_id
            options_path = work / "ExportOptions.plist"
            with options_path.open("wb") as output:
                plistlib.dump(options, output)
            finalizer.save(upload_attempted_at=timestamp(), archive=str(args.archive.resolve()))
            run_xcode(["-exportArchive", "-archivePath", str(args.archive.resolve()), "-exportPath", str(work / "Export"),
                       "-exportOptionsPlist", str(options_path), "-allowProvisioningUpdates", *xcode_arguments], work / "upload.log")
            finalizer.save(upload_command_succeeded_at=timestamp())
            if args.xcode_account:
                raise Pending("Xcode uploaded the archive. Processing and group availability need verification. "
                              "Resume with iOS/dev finalize --resume " + str(path))
        result = finalizer.run(inspect_only=args.command == "status")
        print(json.dumps({key: result.get(key) for key in ("identity", "outcome", "group_name", "group_assigned", "processing_state", "internal_state", "external_state", "review_state")}, indent=2))
        return 0
    except Pending as error:
        finalizer.save(outcome="pending", detail=str(error))
        print(str(error), file=sys.stderr)
        return 2
    except (ReleaseError, OSError, ValueError) as error:
        finalizer.save(outcome="failed", detail=str(error))
        if args.command in {"release", "upload"} and not args.resume and "upload_attempted_at" not in receipt:
            hint = "Upload did not start. Resolve the error, then retry with a new receipt path."
        else:
            hint = "Resume: python3 Scripts/TestFlight.py finalize --resume " + str(path)
        print(str(error) + "\n" + hint, file=sys.stderr)
        return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ReleaseError, OSError, ValueError) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
