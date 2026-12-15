#!/bin/bash
# Measure the native workspace with disposable sessions in an isolated build.
set -euo pipefail

if [[ "${1:-}" = --help || "${1:-}" = -h ]]; then
  cat <<'HELP'
Usage: bash Scripts/Benchmark-Chats.sh [--memory]

Build and run the macOS chat interaction benchmarks. No app is launched or installed.
Use --memory to measure peak memory of the interaction and visited-chat tests separately.
Set THOUGHTSTREAM_CHAT_BENCHMARK=4,12,32 to choose workspace sizes.
Set THOUGHTSTREAM_CHAT_AUTOMATIC=1 to skip manual divider sizing before edits.
Set THOUGHTSTREAM_CHAT_DISPLAY=1 to include drawing in visible test windows.
Set THOUGHTSTREAM_CHAT_ARCHIVE=750 to include unopened chats in other projects.
Set THOUGHTSTREAM_HISTORY_MESSAGES=300 to choose a long transcript length.
See Scripts/Chat-Performance.md for the complete workload and timing definitions.
HELP
  exit 0
fi
memory=false
if [[ "${1:-}" = --memory ]]; then
  memory=true
  shift
  export THOUGHTSTREAM_CHAT_BENCHMARK="${THOUGHTSTREAM_CHAT_BENCHMARK:-32}"
  export THOUGHTSTREAM_CHAT_ROUNDS="${THOUGHTSTREAM_CHAT_ROUNDS:-4}"
fi
[[ $# -eq 0 ]] || { echo "Unexpected arguments. Use --help for usage." >&2; exit 2; }

project="$(cd "$(dirname "$0")/.." && pwd)"
source_root="$(mktemp -d -t thoughtstream-chat-benchmark)"
trap 'rm -rf "$source_root"' EXIT
rsync -a --exclude .DS_Store "$project/Sources" "$project/Tests" "$source_root/"
cp "$project/Package.swift" "$source_root/"
if [[ -f "$project/Package.resolved" ]]; then cp "$project/Package.resolved" "$source_root/"; fi

export THOUGHTSTREAM_CHAT_BENCHMARK="${THOUGHTSTREAM_CHAT_BENCHMARK:-1,2,4,12,32}"
export THOUGHTSTREAM_CHAT_ROUNDS="${THOUGHTSTREAM_CHAT_ROUNDS:-8}"
export THOUGHTSTREAM_RESIZE_STEPS="${THOUGHTSTREAM_RESIZE_STEPS:-40}"
export THOUGHTSTREAM_VISITED_CHATS="${THOUGHTSTREAM_VISITED_CHATS:-24}"
export THOUGHTSTREAM_LOG_LINES="${THOUGHTSTREAM_LOG_LINES:-2000}"
export THOUGHTSTREAM_HISTORY_MESSAGES="${THOUGHTSTREAM_HISTORY_MESSAGES:-300}"

if [[ "$memory" = true ]]; then
  # Keep compiler memory out of the measurement. Each scenario gets a fresh
  # test runner so the high-water mark only describes that scenario.
  swift test --package-path "$source_root" --configuration release --jobs 4 list > "$source_root/tests.txt"
  bin="$(swift build --package-path "$source_root" --configuration release --show-bin-path)"
  runner="$(xcrun --find xctest)"
  cd "$bin"
  for scenario in testChatInteractions testResizeAfterVisitingEveryChat; do
    identifier="ThoughtStreamTests.ChatInteractionPerformanceTests/$scenario"
    grep -Fxq "$identifier" "$source_root/tests.txt" || { echo "Missing test $identifier" >&2; exit 1; }
    /usr/bin/time -l /usr/bin/env DYLD_FRAMEWORK_PATH="$bin" "$runner" \
      -XCTest "$identifier" "$bin/ThoughtStreamTests.xctest"
  done
  exit 0
fi

swift test --package-path "$source_root" --configuration release --jobs 4 \
  --filter 'ChatInteractionPerformanceTests|ColumnResizePerformanceTests'
