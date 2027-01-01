#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/stores.sh install
{ read -r vm_exe; read -r redis_exe; } < <(scripts/stores.sh paths)
dir=$(mktemp -d .build/integration.XXXXXX)
service=${dir##*/}
base=$((20000 + $$ % 20000))
a=$base b=$((base+1)) metrics=$((base+2)) redis_port=$((base+3))
first='' second='' vm='' redis=''

cleanup() {
  local result=$?
  trap - EXIT
  # Let collectors drain while both stores are still available.
  for pid in "${first:-}" "${second:-}" "${vm:-}" "${redis:-}"; do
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

# Use disposable services. Never affect the developer’s dashboard.
export BIND_ADDR=127.0.0.1
export VM_WRITE_URL=http://127.0.0.1:$metrics/api/v1/import/prometheus VM_QUERY_URL=http://127.0.0.1:$metrics/api/v1/query
export REDIS_HOST=127.0.0.1 REDIS_PORT=$redis_port
start_metrics() {
  "$vm_exe" -storageDataPath="$dir/metrics" -httpListenAddr="127.0.0.1:$metrics" \
    -retentionPeriod=25h -dedup.minScrapeInterval=1ms -search.latencyOffset=1s -search.cacheTimestampOffset=1m >"$dir/vm.log" 2>&1 &
  vm=$!
  ready "$vm" "$metrics" health
}
redis_cli() {
  # Never send test commands to another Redis instance if the port is busy.
  env -u REDISCLI_AUTH redis-cli -s "$dir/redis/test.sock" -e --raw "$@"
}
start_redis() {
  mkdir -p "$dir/redis"
  "$redis_exe" --dir "$dir/redis" --bind "$REDIS_HOST" --port "$redis_port" \
    --unixsocket test.sock --appendonly yes --appendfsync everysec --save "" >"$dir/redis.log" 2>&1 &
  redis=$!
  for _ in {1..60}; do
    kill -0 "$redis" || return 1
    if [[ $(redis_cli PING 2>/dev/null) == PONG ]]; then return; fi
    sleep 0.5
  done
  echo "Timed out waiting for Redis on $redis_port" >&2
  return 1
}
start_metrics
start_redis
