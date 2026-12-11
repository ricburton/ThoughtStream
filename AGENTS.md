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

The user wants models kept on the latest, most capable available releases.
When maintaining model defaults or catalogs, check every supported provider's
current official documentation and the installed runtime's model availability.
Prefer capability over cost or speed unless the user explicitly chooses otherwise.
Use the strongest compatible model actually available to the account; report
newer flagships that the runtime does not yet expose rather than claiming access.
Keep explicit conversation choices and historical test fixtures intact. This
policy does not authorize app restarts or automatic model downloads.

Before each requested app update or release, repeat the official provider and
runtime model checks; do not carry forward an older availability conclusion.
Check the bundled Codex runtime as well as the standalone CLI, and update its
pinned version and verified package checksums when newer model support needs it.
Keep automatic catalog checks at launch, on model-picker use, and while the app
is open. Catalog refreshes must preserve explicit conversation model choices.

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
