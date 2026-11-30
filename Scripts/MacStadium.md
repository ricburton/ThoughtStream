# Live development on MacStadium

ThoughtStream's working files sync in both directions using Mutagen over the
existing `thoughtstream-macstadium` SSH connection.

| Machine | Live working directory |
| --- | --- |
| This Mac | `/Users/richardburton/Documents/ChatGPT/ThoughtStream` |
| MacStadium | `/Users/administrator/Projects/ThoughtStream-Live` |

Use **ThoughtStream-Live** for new remote work. The older remote
`/Users/administrator/Projects/ThoughtStream` checkout is retained separately;
it is not part of this sync. Its newer iOS commit (`160cce9`) and five modified
iOS files were brought into the local checkout before creating the live copy.
The original patch and previous local commit are retained under
`.git/thoughtstream-sync-backups/2026-11-30/` locally.

## Hand off work

Run these from this Mac's project directory:

```sh
python3 Scripts/MacStadium.py status
python3 Scripts/MacStadium.py shell
python3 Scripts/MacStadium.py build
python3 Scripts/MacStadium.py ios-build
python3 Scripts/MacStadium.py test --filter PythonSnippetTests
```

`shell` opens the remote live folder for editing. Every handoff first flushes
sync and checks for conflicts, connection failures and filesystem errors.
`build`, `ios-build` and `test` use fresh retained source snapshots and separate
build directories. The iOS build targets the simulator without signing. None
of these commands installs or launches ThoughtStream. Snapshot creation is a
file copy, not an atomic checkpoint; coordinate edits for a reproducible build.

Remote source edits automatically return here. Run Git commits, branch changes,
pulls and merges on **this Mac**. The live remote directory intentionally has
no `.git` directory. Use an independent remote checkout for jobs that need their
own branch or Git history; integrate their changes deliberately.

## Sync behavior

Mutagen's `two-way-safe` mode preserves competing edits as conflicts rather than
choosing one version. It detects file changes continuously and retries failed
connections. The local `io.mutagen.mutagen` LaunchAgent starts the daemon at login
and keeps it running. This Mac must be awake, logged in and network-connected
for live sync. Changes made while disconnected catch up after reconnection.

Build outputs, Git metadata, dependency caches, Xcode user state, credentials
and signing files are excluded by [macstadium-sync.yml](macstadium-sync.yml).
Vercel and Wrangler local state (`.vercel`, `.wrangler`, `.dev.vars*`) is also
excluded; example environment files remain shareable.
The sync includes uncommitted source files and both the macOS and iOS projects.
It does not sync app conversations, installed apps, or provider accounts.

```sh
python3 Scripts/MacStadium.py flush
python3 Scripts/MacStadium.py pause
python3 Scripts/MacStadium.py resume
```

For a conflict, `status` lists the affected paths. Preserve both versions, merge
the desired contents, and write the same resolved file on both machines before
flushing again. Other nonconflicting files can continue syncing. Do not use a
force-winner mode to clear conflicts.

## Verified on 2026-11-30

- Automatic local-to-remote-to-local file round trip completed in 1.98 seconds
  without forcing sync.
- File creation, edits and deletions propagated in both directions. Synthetic
  credential and dependency-cache files remained excluded.
- Simultaneous conflicting edits preserved both versions and blocked handoff;
  resolving both copies restored normal sync.
- All 289 tracked files and four new sync utilities/documents matched by SHA-256.
- The session reconnected after restarting the sync daemon.
- An isolated macOS debug build and unsigned iOS Simulator build both succeeded
  from the remote live tree. App launches and the app test suites were not run.

## Installation and recovery

Installed on 2026-11-30 with Mutagen 0.18.1. The session is named
`thoughtstream-macstadium`. The native daemon persists its session state in
`~/.mutagen`; the login service is
`~/Library/LaunchAgents/io.mutagen.mutagen.plist`.

For a fresh setup, first align and back up any pre-existing source trees. Then:

```sh
brew tap mutagen-io/mutagen
brew install mutagen-io/mutagen/mutagen
mutagen daemon register
mutagen daemon start
mutagen sync create --name thoughtstream-macstadium \
  --no-global-configuration \
  --configuration-file Scripts/macstadium-sync.yml \
  "$PWD" \
  thoughtstream-macstadium:/Users/administrator/Projects/ThoughtStream-Live
python3 Scripts/MacStadium.py flush
```

Do not create duplicate sessions for these paths. Ignore configuration is copied
into a session when it is created; editing the YAML does not change the running
session. To change it, flush and pause first, preserve both trees, terminate only
this session, and recreate it with the updated configuration. To disable this
project's sync without affecting files, use `pause`.

References: [Mutagen sync modes](https://mutagen.io/documentation/synchronization/),
[Git workflow](https://mutagen.io/documentation/synchronization/version-control-systems/),
[daemon lifecycle](https://mutagen.io/documentation/introduction/daemon/).
