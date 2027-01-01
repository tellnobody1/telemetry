#!/bin/sh
# Translate termination into a drain request, including under container PID 1.
set -eu
cd "$(dirname "$0")/.."
mkdir -p "${ERROR_HISTORY_DIR:-.build/errors}"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/telemetry.XXXXXXXX")
export TELEMETRY_STOP_FILE="$tmp/stop"
trap 'rmdir "$tmp" 2>/dev/null || true' EXIT
finish() {
  trap '' TERM INT
  : > "$TELEMETRY_STOP_FILE"
  result=0
  wait "$pid" || result=$?
  rm -f "$TELEMETRY_STOP_FILE"
  exit "$result"
}
trap finish INT TERM
(trap '' INT; exec .build/ucm/unison/unisonrt .build/main.uc) &
pid=$!
wait "$pid"
