#!/usr/bin/env bash
# Stop the Zeebe broker started by start.sh. Pass --clean to also delete its
# data directory (deployed processes and instances).
set -euo pipefail

ZEEBE_HOME="${ZEEBE_HOME:-/tmp/claude-0/-home-user-busybee/0dcf41fe-c8df-5cd1-be81-f3bd0f1da262/scratchpad/zeebe}"
PID_FILE="$ZEEBE_HOME/zeebe.pid"

if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
  pid=$(cat "$PID_FILE")
  kill -TERM "$pid"
  for _ in $(seq 1 30); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  if kill -0 "$pid" 2>/dev/null; then
    echo "Zeebe did not stop within 30s; sending KILL"
    kill -KILL "$pid" || true
  fi
  echo "Zeebe stopped (pid $pid)"
else
  echo "Zeebe is not running"
fi
rm -f "$PID_FILE"

if [ "${1:-}" = "--clean" ]; then
  rm -rf "$ZEEBE_HOME/data"
  echo "Removed $ZEEBE_HOME/data"
fi
