#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/fixture.sh"
UDP_PORT=$a HTTP_PORT=$a COLLECTOR_ID="$service-a" scripts/run.sh >"$dir/a.log" 2>&1 &
first=$!
UDP_PORT=$b HTTP_PORT=$b COLLECTOR_ID="$service-b" scripts/run.sh >"$dir/b.log" 2>&1 &
second=$!
ready "$first" "$a" ready
ready "$second" "$b" ready

report() {
  printf 'service: "%s" %s\n' "$service" "$1" | protoc --encode=telemetry.v1.Report proto/telemetry.proto
}
report 'failure { group_id: "timeout" exception_type: "Timeout" exception_message: "retry" }' > "$dir/error"
report 'timing { operation: "publish" duration_us: 1000 }' > "$dir/fast"
report 'timing { operation: "publish" duration_us: 100000 }' > "$dir/slow"

send() {
  for ((i=0; i<$2; ++i)); do
    cat "$dir/error" >&"$1"
    sleep 0.02
    cat "$dir/$3" >&"$1"
    sleep 0.02
  done
}

expect_snapshot() {
  local url=http://127.0.0.1:$1/telemetry.v1.Dashboard/GetSnapshot
  for _ in {1..45}; do
    if curl -fsS --noproxy '*' --max-time 10 -H 'Content-Type: application/proto' \
         -H 'Connect-Protocol-Version: 1' --data-binary '' "$url" |
       protoc --decode=telemetry.v1.Snapshot proto/telemetry.proto > "$dir/snapshot" &&
       awk -v svc="$service" -v count="$2" -v p99="$3" -v gap="$4" '
         {gsub(/"/,"",$2)}
         $1 == "stale:" && $2 == "true" {bad=1}
         $1 == "seconds:" {w=$2}
         $1 == "errors" {w=0}
         $1 == "service:" {ours=($2 == svc)}
         ours && $1 == "group_id:" && $2 == "timeout" {errors++}
         ours && $1 == "operation:" && $2 == "publish" {operations[w]++}
         ours && $1 == "name:" && $2 == "workers.active" {gauges++}
         ours && $1 == "value:" && $2 == 0 {empty++}
         $1 == "gauges_incomplete:" && ($2 == "true") == gap {coverage++}
         ours && $1 == "count:" && $2 == count {rows[w]++}
         ours && $1 == "p99_us:" && $2 >= p99*.95 && $2 <= p99*1.05 {timing[w]++}
         $1 == "incomplete:" && $2 == "true" {incomplete[w]=1}
         function ok(s) {return operations[s]==1 && rows[s]==1 && timing[s]==1 && incomplete[s]+0==gap}
         END {exit !(!bad && gauges==1 && empty==1 && coverage==1 && errors==1 && rows[0]==1 && ok(300) && ok(3600) && ok(86400))}
       ' "$dir/snapshot"; then
      echo "$1 returned $2 errors and timings, p99 near $3 us, incomplete=$4"
      return
    fi
    sleep 2
  done
  return 1
}

exec 3>"/dev/udp/127.0.0.1/$a" 4>"/dev/udp/127.0.0.1/$b"
report 'gauge { name: "workers.active" value: 9 }' >&3
send 3 60 fast
report 'gauge { name: "workers.active" value: 0 }' >&4
send 4 39 fast
send 4 1 slow
expect_snapshot "$a" 100 1000 0
expect_snapshot "$b" 100 1000 0

# The launcher execs the collector. Kill only the process we just started.
[[ $(ps -ww -p "$second" -o command=) == "bun $PWD/.build/collector.mjs" ]]
kill -KILL "$second"
wait "$second" || true
second=''
send 3 3 fast
send 3 2 slow
expect_snapshot "$a" 105 100000 1

# A graceful stop must publish this final example before the collector exits.
report 'failure { group_id: "timeout" exception_type: "Timeout" exception_message: "final" }' >&3
sleep 0.2
kill -TERM "$first"
wait "$first"
first=''
end=$(( $(date +%s) + 20 ))
drained=false
for _ in {1..30}; do
  if curl -fsS --noproxy '*' --max-time 3 -G "http://127.0.0.1:$metrics/api/v1/export" \
       --data-urlencode 'match[]={__name__=~"telemetry_(errors|first|last|presence)"}' \
       --data-urlencode "end=$end" |
     jq -se 'all(.[]; .metric.__name__ == "telemetry_presence") and ([.[].values[]] | max) == 2' >/dev/null; then
    echo "VictoriaMetrics contains the stop marker and no error metrics"
    drained=true
    break
  fi
  sleep 0.5
done
[[ $drained == true ]] || { echo "Missing stop marker or unexpected error metrics" >&2; exit 1; }

# Reopen the Redis AOF with empty metrics. Both collectors' totals and the
# latest example must survive, including the last interval closed on drain.
kill -TERM "$vm" "$redis"
wait "$vm"; vm=''
wait "$redis"; redis=''
mv "$dir/metrics" "$dir/old-metrics"
start_metrics
start_redis
UDP_PORT=$a HTTP_PORT=$a scripts/run.sh >"$dir/restarted.log" 2>&1 &
first=$!
ready "$first" "$a" ready
for _ in {1..35}; do
  if curl -fsS --noproxy '*' --max-time 5 -H 'Content-Type: application/proto' --data-binary '' \
      "http://127.0.0.1:$a/telemetry.v1.Dashboard/GetSnapshot" |
    protoc --decode=telemetry.v1.Snapshot proto/telemetry.proto > "$dir/snapshot" &&
    grep -q 'count: "106"' "$dir/snapshot" && grep -q 'exception_message: "final"' "$dir/snapshot" &&
    grep -q 'errors_incomplete: false' "$dir/snapshot" && grep -q 'samples_unavailable: false' "$dir/snapshot" &&
    grep -q 'stale: false' "$dir/snapshot"; then
    echo 'Redis restored all 106 errors and the final example after restart with empty metrics'
    exit 0
  fi
  sleep 1
done
cat "$dir/snapshot"
exit 1
