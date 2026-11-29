#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
PORT="${THOUGHTSTREAM_DASHBOARD_PORT:-43110}"
URL="http://127.0.0.1:${PORT}"

if ! lsof -iTCP:"$PORT" -sTCP:LISTEN -t >/dev/null 2>&1; then
  nohup python3 "$DIR/server.py" --port "$PORT" >/tmp/thoughtstream-state-dashboard.log 2>&1 &
  for _ in $(seq 1 20); do
    if curl -fsS "$URL/api/state" >/dev/null 2>&1; then
      break
    fi
    sleep 0.2
  done
fi

open "$URL"
