#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/stores.sh install
{ read -r vm_exe; read -r vl_exe; } < <(scripts/stores.sh paths)
dir=$(mktemp -d .build/integration.XXXXXX)
service=${dir##*/}
base=$((20000 + $$ % 20000))
a=$base b=$((base+1)) metrics=$((base+2)) logs=$((base+3))

cleanup() {
  local result=$?
  trap - EXIT
  # Let collectors drain while both stores are still available.
  for pid in "${first:-}" "${second:-}" "${vm:-}" "${vl:-}"; do
    [[ -n $pid ]] || continue
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  if (( result == 0 )); then rm -r "$dir"
  else echo "See $dir for logs and the last snapshot" >&2; fi
  exit "$result"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

ready() {
  for _ in {1..60}; do
    kill -0 "$1" || return 1
    if curl -fs --noproxy '*' --max-time 2 "http://127.0.0.1:$2/$3" >/dev/null; then return; fi
    sleep 0.5
  done
  echo "Timed out waiting for $2/$3" >&2
  return 1
}

# Use disposable services. Never affect the developer’s 24-hour dashboard.
export BIND_ADDR=127.0.0.1 ERROR_HISTORY_DIR="$dir/errors"
export VM_WRITE_URL=http://127.0.0.1:$metrics/api/v1/import/prometheus VM_QUERY_URL=http://127.0.0.1:$metrics/api/v1/query
export VL_WRITE_URL=http://127.0.0.1:$logs/insert/jsonline VL_QUERY_URL=http://127.0.0.1:$logs/select/logsql/query
start_metrics() {
  "$vm_exe" -storageDataPath="$dir/metrics" -httpListenAddr="127.0.0.1:$metrics" \
    -retentionPeriod=25h -dedup.minScrapeInterval=1ms -search.latencyOffset=1s -search.cacheTimestampOffset=1m >"$dir/vm.log" 2>&1 &
  vm=$!
  ready "$vm" "$metrics" health
}
start_logs() {
  "$vl_exe" -storageDataPath="$dir/logs" -httpListenAddr="127.0.0.1:$logs" \
    -retentionPeriod=25h >"$dir/vl.log" 2>&1 &
  vl=$!
  ready "$vl" "$logs" health
}
start_metrics
start_logs
