# Mac chat performance review

11 December 2026 · Native macOS workspace · Release builds

With 32 chats open, moving a chat fell from 134.1 to 2.3 ms. Each divider step fell from 31.0 to 3.9 ms. Adding a draft fell from 85.6 to 27.7 ms, and preparing its dismissal fell from 193.3 to 10.7 ms. Peak memory footprint in a separate 32-chat exercise fell by 54%.

The main delays came from rebuilding nested split views, rewrapping text outside the viewport, redrawing the workspace for dismissal and reloading sidebar history on selection changes.

## What changed

- **Adding and moving** use one native split view per row or stack. The first split, the return to a single chat and reordering within a row keep the original editor mounted. Drop previews follow the hit view's ancestors. Merging nested rows preserves the surrounding hosts.
- **Resizing** computes the space for the row in one pass. It preserves the reader's text selection, position and follow mode. Chats following the latest reply keep several screens of formatted text. Scrolling up, Find and Select All can still reach the complete history. Changing font scale preserves the current range of messages and selection. Output too long to fit in a collapsed card stays collapsed without measuring every line during a drag.
- **Dismissing** reuses displayed layers for the transition. The remaining panes finish layout immediately. The overlay ignores input, cancels on further changes and respects Reduce Motion. Wide, manually sized rows keep the widths of surviving chats. Smaller groups still rebalance to fill the window.
- **Opening and navigating** build editors as they come into view. Distant idle panes detach from layout with their drafts intact. Focused panes, active turns, pending messages and image imports are protected. Jumps beyond two viewports go straight to the destination with a short fade. Nearby selections still slide. Long conversations open to a recent page of complete messages. Older messages load as the reader scrolls up.
- **Sidebar and persistence** use session and project indexes. Selecting an existing chat, moving it or creating a blank draft no longer reloads the archive. Saved layouts keep the existing binary format with balanced runs to limit nesting. Background history trimming only sorts eligible resident histories.

## Measurements

These are milliseconds on one Apple M2 Mac running macOS 27.2.1 with Swift 6.4.2. Each comparison uses the same machine for both versions. The baseline is the working tree immediately before the optimization, including pre-existing local work. Both builds use the same benchmark actions. The fixture locates the first divider in each version’s view hierarchy. The two snapshots were checked against source hashes. Unless marked as a single run, each result is the median across three runs. The order of the two builds reversed on the second pass. Smaller numbers mean less time spent waiting for the synchronous operation.

### A workspace with 32 chats

| Action | Before, ms | After, ms | Time spent |
| --- | ---: | ---: | ---: |
| Restore a workspace | 694.5 | 219.2 | 68.4% less |
| Add a chat | 85.6 | 27.7 | 67.7% less |
| Move a chat one position | 134.1 | 2.3 | 98.3% less |
| Show a drop preview | 0.196 | 0.085 | 56.6% less |
| Move the divider by two points | 31.0 | 3.9 | 87.3% less |
| Move the divider, 95th percentile | 34.1 | 5.8 | 83.1% less |
| Dismiss a chat | 193.3 | 10.7 | 94.5% less |
| Move keyboard focus | 1.5 | 0.824 | 43.8% less |

### Scaling with open chat count

Values show before → after, in milliseconds. The edit loop follows a manual resize.

| Open chats | Restore | Add | Move | Resize step | Dismiss |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 2 | 188.7 → 164.4 | 65.2 → 32.5 | 28.0 → 1.7 | 9.9 → 5.5 | 97.9 → 18.7 |
| 4 | 234.9 → 198.7 | 81.7 → 44.9 | 50.4 → 1.9 | 9.7 → 3.4 | 152.5 → 47.1 |
| 12 | 398.9 → 226.1 | 65.5 → 28.2 | 83.2 → 2.0 | 17.5 → 3.5 | 158.7 → 10.9 |
| 32 | 694.5 → 219.2 | 85.6 → 27.7 | 134.1 → 2.3 | 31.0 → 3.9 | 193.3 → 10.7 |

### Adding and dismissing without manually sizing panes first

| Chats before the action | Add, ms | Dismiss, ms |
| ---: | ---: | ---: |
| 1 | 53.7 → 36.3 | 64.5 → 16.4 |
| 2 | 63.9 → 34.1 | 95.3 → 19.6 |
| 4 | 84.1 → 43.2 | 150.6 → 45.4 |
| 12 | 62.5 → 28.4 | 120.8 → 11.0 |

When four chats become five, every visible chat has to wrap its text again to fit. That is still the most expensive common edit here. In a wider scrolling row the existing columns can keep their widths. This is why adding and dismissing a chat sometimes cost less with 32 chats open than with four.

### With four open chats and 750 more saved

| Action | Before, ms | After, ms | Time spent |
| --- | ---: | ---: | ---: |
| Select an open chat from the sidebar | 18.2 | 2.2 | 88.1% less |
| Add a blank chat | 93.5 | 41.9 | 55.2% less |
| Dismiss that draft | 170.6 | 46.6 | 72.7% less |
| Dismiss a chat with messages | 106.5 | 14.7 | 86.2% less |
| Reopen it with its draft | 103.2 | 57.1 | 44.7% less |

### Long histories and repeated use

| Workload | Before, ms | After, ms | Time spent |
| --- | ---: | ---: | ---: |
| Resize the window after visiting all 24 chats | 167.8 | 17.7 | 89.5% less |
| Drag a divider with four long conversations | 19.3 | 4.4 | 77.0% less |
| Drag a divider with four long conversations, 95th percentile | 23.5 | 7.7 | 67.1% less |
| Open a 300-message transcript | 99.0 | 10.9 | 89.0% less |
| Resize a collapsed 2,000-line output block | 39.8 | 0.317 | 99.2% less |

The updated 300-message test initially formatted 10 messages, down from 95. Both builds retained the full conversation. After visiting all 24 chats and returning to the start, the updated workspace kept five mounted, down from 24. Resizing the window still had occasional longer steps. The slowest measured step in those three updated runs took 61.9 ms.

For a separate scale check, the updated build opened a 193-chat workspace in 427.0 ms. Its median add, move, resize and dismiss times were 35.4, 5.3, 8.2 and 17.7 ms respectively. This was a single run of the updated build.

## Peak memory

These independent runs used the local M4 Max on macOS 26.6.2. Each entry is the median of three fresh release XCTest processes per build, measured in MiB by `/usr/bin/time -l`. The 32-chat runs include four editing cycles with 24 divider steps, focus and move operations. The second scenario visits all 24 chats before resizing the window. Both measurements include XCTest and AppKit. They track different kinds of memory, so they should not be added together.

| Scenario | Metric | Before, MiB | After, MiB | Change |
| --- | --- | ---: | ---: | ---: |
| 32 chats, four add and dismiss cycles | Peak footprint | 933.9 | 428.7 | 54.1% less |
| 32 chats, four add and dismiss cycles | Peak resident memory | 692.8 | 248.2 | 64.2% less |
| 24 chats visited, 16 window resizes | Peak footprint | 364.5 | 245.5 | 32.7% less |
| 24 chats visited, 16 window resizes | Peak resident memory | 470.8 | 335.0 | 28.8% less |

A distant pane can keep its previously rendered content and draft for the return trip. Dismissing the pane releases its controller and text views. The session can stay in history for reopening. Peak values do not predict steady-state memory in a personal workspace.

## How the tests work

The benchmark uses a real AppKit workspace window and temporary sessions. The 1,700 × 900 chat fixture uses the Breathe appearance, with 20 messages in each of the first five chats. It sends 50 hover events, 16 keyboard focus changes, 24 two-point divider changes, 16 moves, eight additions and eight dismissals where applicable. The automatic sizing variant skips the manual resize, hover and keyboard steps. Four-chat runs also switch between the first two chats 16 times, dismiss the second conversation eight times and reopen it eight times. Each round checks the two drafts and the reopened messages.

The repeated-use test visits each of 24 chats containing 12 messages before measuring 16 window resizes. The long-conversation fixture uses 30 messages per chat and 40 divider changes. The transcript test times five initial renders at 520 × 400 with 300 messages of about 1,260 characters each. The separate log fixture measures 24 width changes of a rendered output row. The archive fixture adds 750 metadata-only sessions in 60 other projects and checks that their transcripts stay unloaded. These disposable workspaces do not perform background provider discovery or remote summaries.

The primary timings cover the synchronous action and AppKit layout. Each run reports the middle sorted observation (the upper one in an even sample). The divider tail latency uses the observation at zero-based index floor(0.95 × sample count). Opening starts at workspace construction with the synthetic sessions already created. The close action includes preparing the transition. The timer excludes the animation's playback, display refresh, network latency and provider work. Work deferred to a later run loop is also outside the timer. These tests do not measure frame rate or time to a displayed frame in a personal workspace.

## Correctness checks

The regression suite checks draft text, keyboard focus, selected text, scroll anchors, undoing a dismissal, keeping a busy chat attached and preserving the saved pane order. It also checks that the pane controller, activity view, transcript and editor are released after closing six chats. Additional checks covered full-width and half-screen windows, unequal saved widths, a second display and whole-pixel rounding.

Two more exercises ran with temporary test fixtures.

- A deterministic sequence mixed 59 additions, 93 moves, 61 dismissals and 27 resizes. It checked order, geometry, overlap and drafts after each operation.
- Two synthetic replies streamed 288 fragments during 11 moves, 12 add-and-dismiss cycles and 119 resizes. One active chat was dismissed while its reply kept streaming. Reopening it recovered the draft and the text received while closed. Both final transcripts matched their session histories.

Visual checks covered stacked chats in light and dark appearances, aligned columns after a divider drag, and a dismissal overlay compared with the original chat. All used disposable sessions. The checks did not launch or restart the main app.

## Reproduce

Run the following from the project root on a Mac with an active desktop session. Each invocation measures the current checkout. The script uses a private SwiftPM copy, its own build directory and temporary sessions. It removes the copy on exit. It does not install or launch the main app.

```sh
bash Scripts/Benchmark-Chats.sh
THOUGHTSTREAM_CHAT_AUTOMATIC=1 THOUGHTSTREAM_CHAT_BENCHMARK=1,2,4,12 bash Scripts/Benchmark-Chats.sh
THOUGHTSTREAM_CHAT_ARCHIVE=750 THOUGHTSTREAM_CHAT_BENCHMARK=4 bash Scripts/Benchmark-Chats.sh
THOUGHTSTREAM_CHAT_BENCHMARK=193 bash Scripts/Benchmark-Chats.sh
bash Scripts/Benchmark-Chats.sh --memory
```

The opt-in timing tests live in [ChatInteractionPerformanceTests](../Tests/UnfoldTests/ChatInteractionPerformanceTests.swift) and [ColumnResizePerformanceTests](../Tests/UnfoldTests/ColumnResizePerformanceTests.swift). The standard suite includes [interaction regressions](../Tests/UnfoldTests/ChatInteractionRegressionTests.swift), real divider mouse tracking, drag and drop, dismissal interruption, scroll position, selection and project restoration. The new regression checks use view identities, layout counts and content assertions to detect regressions independently of the benchmark times.
