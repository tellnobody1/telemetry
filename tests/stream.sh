#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/fixture.sh"
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy

TELEMETRY_PROXY_TOKEN="$service" UDP_PORT=$a HTTP_PORT=$a scripts/run.sh > "$dir/collector.log" 2>&1 &
first=$!
ready "$first" "$a" ready

# Trigger the outage and recovery only after the client observes each transition.
mkfifo "$dir/steps"
bun tests/stream.mjs "$a" "$service" > "$dir/steps" &
second=$!
while read -r step; do
  case "$step" in
    stop) kill -TERM "$vm"; wait "$vm"; vm='' ;;
    restart) start_metrics ;;
    *) echo "Unexpected streaming test step: $step" >&2; exit 1 ;;
  esac
done < "$dir/steps"
wait "$second"
second=''
echo 'Connect-Web received live, stale and recovered snapshots over a single stream'
