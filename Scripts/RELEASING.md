# ThoughtStream beta releases

The direct beta uses Developer ID signing, Apple notarization and Sparkle 2.10.1.
People download a notarized disk image, `ThoughtStream.dmg`, from the Releases page of
`ricburton/ThoughtStream` (the user asked for this on 2026-11-27; the stable link is
`releases/latest/download/ThoughtStream.dmg`). `ricburton/thoughtstream-releases` only hosts the
signed update feed and the ZIP that installed copies update from. Its README is a fixed pointer.
Do not delete or privatise that repository while installed builds still read their feed from it. Private keys and credentials stay in the local Keychain.

## One-time setup

1. Use the Apple Developer Account Holder's account to create a **Developer ID
   Application** certificate. Install it with its matching private key in the
   login Keychain. `security find-identity -v -p codesigning` must list it.
2. Configure a notarization credential profile without putting passwords in chat,
   shell arguments, source files or release artifacts. Run this interactively:

   ```sh
   xcrun notarytool store-credentials ThoughtStream-Notary
   ```

   Follow its prompts using the Apple account, developer team ID and an
   app-specific password. Creating the app-specific password is a user step.
   App Store Connect API credentials are another supported option.
3. The Sparkle EdDSA private key is in the login Keychain under account
   `ThoughtStream`; `SUPublicEDKey` contains only its public key. Preserve a secure
   backup of that Keychain. Never commit or upload the private key.
4. Sign `appcast.xml` with the matching key. The app requires signed feeds and
   signed archives before extraction. The feed has a `beta` channel.

## Cut a release

Increment `CFBundleVersion` for every release and update
`CFBundleShortVersionString` for user-visible versions. Existing released build
numbers and archives must not be reused or replaced.

```sh
python3 Scripts/Release-Beta.py --publish
```

Use `--output-dir /absolute/private/release-artifacts` to keep the final ZIP,
checksums, manifest and feed outside the default dated Downloads directory.
The output directory must not already exist. Use `--notes-file /path/to/notes.md`
to supply the same Markdown, unchanged, for both GitHub release bodies. This
does not change the embedded Sparkle release notes. For example:

```sh
python3 Scripts/Release-Beta.py --publish \
  --work-dir /absolute/private/release-work \
  --output-dir /absolute/private/release-artifacts \
  --notes-file /absolute/private/release-notes.md
```

The command takes a private source snapshot, assembles the app, signs nested code
inside out with Developer ID and Hardened Runtime, checks bundled tools, submits
to Apple, staples the ticket, and verifies Gatekeeper acceptance. It then creates
an app-only ZIP, signs the beta feed and archive, uploads a draft release, downloads
it to verify its checksum, publishes the release and commits the feed last. It
never installs or launches ThoughtStream. It retains source manifests, logs,
artifacts and notarization receipts for diagnosis.

To prepare while account setup is pending:

```sh
python3 Scripts/Release-Beta.py --prepare-only --work-dir /absolute/private/release-directory
# Later, resume that exact snapshot:
python3 Scripts/Release-Beta.py --work-dir /absolute/private/release-directory --publish
```

`--identity` selects a specific Developer ID identity if multiple are installed.
`--notary-profile` selects a different saved notarization profile. The GitHub CLI
must be authenticated with write access to the release repository. The existing
feed is updated using its expected GitHub content SHA to reject concurrent edits.

Do not label a prepared or ad-hoc-signed app as notarized. A failed submission
publishes nothing. If publication fails after the release becomes visible but
before feed publication, retain its logs and finish that feed update rather than
creating another release using the same build number.

## Update behavior and verification

The app checks every four hours and has a Check for Updates menu command.
Installation always requires a user choice. An update restart is deferred while
a session has an active turn or queue worker. There is no launchd installer,
forced update or automatic development restart. Keep `restarts-paused` in place.

Sparkle system profiling is disabled in the bundle and before the updater starts,
including when an older saved preference enabled it. The updater also allows no
system profile fields. The public feed and download URLs carry no user or device
identifier, and release notes are embedded in the signed feed. Release preparation
rejects bundles that turn on profiling or remove the signed-update requirements.
GitHub still receives the ordinary HTTPS requests needed to serve updates.

ThoughtStream has no analytics SDK. Its Codex, Claude and Grok subprocesses disable
their supported analytics, error/feedback reporting and OpenTelemetry exporters.
Legacy Gemini launches disable OpenTelemetry and prompt logging, but Gemini's
separate `privacy.usageStatisticsEnabled` setting and Antigravity's account-level
telemetry setting remain controlled in those tools; neither has a supported
per-process override. Claude's telemetry opt-out also disables its feature-flag
fetching. These options apply when a runtime starts, without stopping existing
sessions or changing global CLI settings. Provider-side processing and retention
are governed by the selected provider.

The current release checks prove compilation, tool execution, signing,
notarization, archive/feed signatures and uploaded-byte integrity. They do not
launch the main app or prove the interactive update flow. When the user authorizes
an app launch, verify a real old-to-new update on a separate test profile,
including an active chat, persisted history and failed-download recovery.

## Notarization client troubleshooting

Progress output is explicitly disabled, including for JSON submissions, to avoid
progress-formatting crashes observed with notarytool 1.1.0 on macOS 26.6.2.
If Xcode selects an older client than the installed Command Line Tools, select a
client for this release without changing the system toolchain:

```sh
THOUGHTSTREAM_NOTARYTOOL=/Library/Developer/CommandLineTools/usr/bin/notarytool python3 Scripts/Release-Beta.py --publish
```

A transport failure or client crash is not an Apple rejection or proof of invalid
credentials. Client diagnostics remain in the private release work directory.
Check the submission status before retrying. Never publish those diagnostic logs.
