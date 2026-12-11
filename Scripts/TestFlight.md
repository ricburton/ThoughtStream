# iOS TestFlight releases

An iOS upload is complete only after its exact build has finished processing
and the intended TestFlight distribution step is verified. The default group
is **IP**. `Scripts/TestFlight.py` uses Apple's public App Store Connect API and
writes a resumable JSON receipt. It never publishes to the public App Store.

Provide App Store Connect credentials through `ASC_KEY_ID`, `ASC_ISSUER_ID`,
and `ASC_KEY_PATH` (the local `.p8` file). `ASC_TEAM_ID` is optional for Xcode
export. `--key-id`, `--issuer-id`, `--key-path`, and `--team-id` are equivalent
flags. API-only commands can instead use a short-lived `ASC_JWT`; it must remain
valid throughout the operation. Keys and tokens are not included in receipts.
Use a role that can manage TestFlight for this app.

## Build, upload, and finalize

```sh
iOS/dev release --build-number 4 --whats-new-file /absolute/path/to/test-notes.txt
```

This makes an isolated copy of the iOS source, archives a device build, uploads
it, waits for processing, assigns the exact build to IP, and verifies the
result. Choose a new build number explicitly. Xcode automatic build-number
rewriting is disabled so the receipt identifies the uploaded binary exactly.
Use `--work-dir /new/absolute/directory` to choose where to keep its snapshot,
archive, Xcode logs, export options and `testflight.json` receipt.
Source hashes must match before and after copying and match the snapshot. A
concurrent edit triggers a new copy, up to three attempts; an unstable source
tree stops before archiving or uploading. `source-manifest.json` and the release
receipt retain the verified snapshot hashes.

To upload a device archive created elsewhere:

```sh
iOS/dev upload --archive /absolute/path/ThoughtStream.xcarchive \
  --whats-new-file /absolute/path/to/test-notes.txt
```

The wrapper rejects an exact build number already present on App Store
Connect. A failed or uncertain upload is never repeated automatically.

### Using a signed-in Xcode account

On a Mac with Xcode cloud signing and no App Store Connect API key, confirm
the new build number is unused in App Store Connect first. For a device
archive, run the following in the signed-in user's session.

```sh
iOS/dev upload --xcode-account --archive /absolute/path/ThoughtStream.xcarchive \
  --team-id Y2V76WXBUQ --bundle-id app.thoughtstream.mobile \
  --version 0.1.0 --build-number 13 --receipt /absolute/path/build-13/testflight.json
```

This explicit mode uses Xcode for signing and upload. It cannot preflight
Apple's build list or inspect groups. A successful upload returns exit code
2 and a pending receipt. Use `iOS/dev finalize --resume` with API credentials
to check processing and distribute the build. Reuse the receipt for all checks.

## Finish an existing upload

```sh
iOS/dev finalize --version 0.1.0 --build-number 3
iOS/dev finalize --resume /absolute/path/to/testflight.json
```

These commands never build or upload. The app defaults to
`app.thoughtstream.mobile`; `--bundle-id` selects another app explicitly.
`--group` accepts an existing group name or ID and does not create groups or
invite testers. Receipts pin the resolved group ID, so renaming a group cannot
redirect a resumed release. An explicit `--group` change selects another group
after any pending assignment has been resolved. `--whats-new-file` updates the build's What to Test text
(`--locale` defaults to `en-US`) and reads it back before completion. App-level descriptions and review contact
information must already be configured in App Store Connect. Missing metadata
is reported instead of inventing it.

Default `--review auto` submits a processed build for Beta App Review only
when its group is external and the build needs review. Internal groups do not
need Beta App Review. `--review never` deliberately stops after assignment,
unless `--wait-for-testing` also requires availability to be confirmed.
The script waits if another build of the same version occupies the review slot.

`--notify-testers` enables automatic notification after external approval and
reads that setting back before confirming submission. It starts distribution
for an already-approved build. Without it, existing Apple
notification settings are preserved. `--wait-for-testing` requires the build's
TestFlight state to become `IN_BETA_TESTING` before returning success; use it
with `--notify-testers` when external tester availability is the release goal.

Default polling is every 15 seconds with a 30-minute deadline. Customize with
`--poll-interval` (at most 60 seconds) and `--timeout`. A timeout exits with code
2 and saves the pending state. Other errors exit with code 1. Resume with the
receipt after resolving the issue; all completed steps are read back first.
Uncertain POST requests are recorded before sending and are not blindly sent
again. Existing receipts cannot be overwritten by a new upload command; use
`--resume`. A pending group assignment or notes creation must be verified before
changing its group or locale. If Apple never confirms such an action, inspect
its state before starting a new finalization receipt.

## Verification and result meanings

```sh
iOS/dev status --version 0.1.0 --build-number 3
python3 -m unittest discover -s Scripts/tests -p 'test_testflight.py'
```

`status` makes only API reads and saves its observation. Each receipt contains
the exact app/version/build/platform, Apple build/group IDs, processing,
internal/external/review states, assignment confirmation and timestamps.

- `testing`: group membership and Apple TestFlight availability are confirmed.
  Installation on a tester's device is not verified by the API.
- `submitted`: Apple confirms the beta review submission; approval and external
  tester availability are still pending.
- `ready_to_test`: beta approval is confirmed, but tester availability is not.
- `assigned`: assignment is verified and review was explicitly disabled.
- `pending` or `failed`: release finalization is incomplete; keep its receipt.

Do not describe `submitted` as approved or available. Apple's UI label
**Ready to Submit** can coexist with internal testing, so determine the group
type and read its internal/external state rather than relying on that label.

Official references:

- [Build status meanings](https://developer.apple.com/help/app-store-connect/reference/app-uploads/app-build-statuses)
- [Internal tester groups](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers)
- [External testing and review](https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers)
- [Group assignment API](https://developer.apple.com/documentation/appstoreconnectapi/post-v1-betagroups-_id_-relationships-builds)
- [Beta review submission API](https://developer.apple.com/documentation/appstoreconnectapi/post-v1-betaappreviewsubmissions)
- [Build beta details](https://developer.apple.com/documentation/appstoreconnectapi/get-v1-builds-_id_-buildbetadetail)
