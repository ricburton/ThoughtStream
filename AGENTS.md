# ThoughtStream development

The user explicitly stopped automatic app restarts on 2026-10-25 after a restart
loop. Keep `~/Library/Caches/UnfoldNative/restarts-paused` in place. Do not launch,
quit/relaunch, or schedule installation of the main app as development validation
unless the user subsequently asks for that action. Compiling, testing, signing,
and installing with `Scripts/Install-and-Restart.py <app> --no-open` are allowed.
Do not recreate the removed `com.thoughtstream.install-conversation-resize` job,
and never run the one-shot installer as a KeepAlive launchd job.

Other chats may be editing this checkout. Use `Scripts/Build-Isolated.sh` or a
private source snapshot and build directory; preserve unrelated changes. Test
fixtures may start isolated local Codex runtimes without opening the main app.

At every significant project milestone, commit the completed work and push it
to GitHub in the same session. Verify the remote branch and commit and give the
user a link. When branches have diverged, preserve both histories and back up
the tested source on a named branch. Pair every significant iOS milestone with
a TestFlight build for the user's existing tester account, as described below.

For every completed iOS app change, increment the iOS build number in
`iOS/project.yml` and the Xcode project, test the changed app, and upload the
new build to TestFlight. Ensure the build is available to the user's existing
tester account. Verify availability in the tester group or from Apple's
build-specific “available to test” notification. If distribution is blocked,
report the build number, its Apple processing status, and the remaining step.

The user wants models kept on the latest, most capable available releases.
When maintaining model defaults or catalogs, check every supported provider's
current official documentation and the installed runtime's model availability.
Prefer capability over cost or speed unless the user explicitly chooses otherwise.
Use the strongest compatible model actually available to the account; report
newer flagships that the runtime does not yet expose rather than claiming access.
Keep explicit conversation choices and historical test fixtures intact. This
policy does not authorize app restarts or automatic model downloads.

# MacStadium development handoff

This working tree syncs bidirectionally to
`thoughtstream-macstadium:/Users/administrator/Projects/ThoughtStream-Live`.
Use that live directory for remote work; the older remote `Projects/ThoughtStream`
checkout is separate. Run `python3 Scripts/MacStadium.py status` before handoff.
The `shell`, `build`, `ios-build`, and `test` subcommands flush and verify sync;
builds/tests use isolated snapshots. Git operations belong on the local Mac;
the live remote tree has no `.git`. Conflicting edits require manual resolution.
See `Scripts/MacStadium.md` for operation, exclusions and recovery.

# iOS TestFlight release completion

Every iOS build pushed to App Store Connect must complete the TestFlight
finalization step. Use `iOS/dev release` or `iOS/dev upload`, which call
`Scripts/TestFlight.py`; an upload success alone is not a completed release.
For an existing upload, use `iOS/dev finalize` with its exact version and build
number, or resume its saved receipt. Wait for processing, verify assignment to
the intended group (currently IP), submit Beta App Review when that group is
external and review is needed, and verify Apple's resulting state. Do not infer
external review is needed from "Ready to Submit" alone. Report submission,
Apple approval, and tester availability separately. Preserve the receipt and
report pending/failed steps; never silently repeat an uncertain upload.
See `Scripts/TestFlight.md`. This rule does not authorize a public App Store
release or any macOS app restart.
