#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/fixture.sh"
t=$(( $(date +%s) / 10 * 10 - 10 ))
bucket() {
  local labels="svc=\"fixture\",key=\"charge\",run=\"$2\"" time=$((t - $1))
  echo "telemetry_bin{$labels,bin=\"$3\"} $4 ${time}000"
}
request() { curl -fsS --noproxy '*' --max-time 5 "$@"; }
{
  bucket 88200 A 400 99999
  bucket -300 B 400 99999
  bucket 86400 A 400 99999
  bucket 7200 A 213 9900
  bucket 120 B 319 1
  # This row must age out of the five-minute view during the outage tests.
  echo "telemetry_bin{svc=\"fixture\",key=\"expires\",run=\"A\",bin=\"0\"} 1 $((t-260))000"
  echo "telemetry_gauge{svc=\"fixture\",key=\"active\",run=\"A\"} 5 $((t-260))000"
} | request "$VM_WRITE_URL" --data-binary @-
for _ in 1 2; do
  bucket 1200 B 266 99 | request "$VM_WRITE_URL" --data-binary @-
done
# Finish the historical backfill before the collector's first cached query.
request -X POST "http://127.0.0.1:$metrics/internal/force_flush"

key='telemetry:error:fixture|charge'
month=$((31 * 86400))
summary() {
  local time=$((t - $1))
  redis_cli --eval backend/record.lua "$key" , "$2" "$((time-10))" "$3" "$((time-3))" "$((time-1))" \
    "[\"Timeout\",\"$4\",\"frame1\"]" >/dev/null
}
# A group expires after inactivity. A new occurrence starts a fresh count.
summary 7200 A 99 expired
[[ $(redis_cli EXPIRETIME "$key") == "$((t-7201+month))" ]]
redis_cli EXPIREAT "$key" "$t" >/dev/null
[[ $(redis_cli EXISTS "$key") == 0 ]]
summary 3600 A 9 recent
[[ $(redis_cli HGET "$key" count) == 9 ]]

# Simulate a group that has remained active for six months.
old=$((t - 180 * 86400))
redis_cli HSET "$key" first "$old" count 69 >/dev/null
redis_cli EXPIREAT "$key" "$((t-3601+month))" >/dev/null
summary 1200 A 8 earlier
summary 120 A 2 latest
[[ $(redis_cli EXPIRETIME "$key") == "$((t-121+month))" ]]
# Exact and older replays must be ignored. B contributes its own count
# for the same interval without replacing the latest example or expiry.
summary 120 A 2 latest
summary 1200 A 8 earlier
[[ $(redis_cli HGET "$key" count) == 79 ]]
summary 1200 B 8 earlier
[[ $(redis_cli EXPIRETIME "$key") == "$((t-121+month))" ]]

TELEMETRY_PROXY_TOKEN="$service" UDP_PORT=$a HTTP_PORT=$a scripts/run.sh > "$dir/collector.log" 2>&1 &
first=$!
ready "$first" "$a" ready
url="http://127.0.0.1:$a/telemetry.v1.Dashboard/GetSnapshot"

# Readiness stays available. Assets and data require the reverse proxy.
status() { curl --noproxy '*' --max-time 5 -sS -o /dev/null -w '%{http_code}' "$@"; }
for path in / /app.js /app.css; do
  [[ $(status "http://127.0.0.1:$a$path") == 404 ]]
  [[ $(status -H "X-Telemetry-Proxy-Token: $service" "http://127.0.0.1:$a$path") == 200 ]]
done
[[ $(status -H 'Content-Type: application/proto' --data-binary '' "$url") == 404 ]]
[[ $(status -H 'X-Telemetry-Proxy-Token: wrong' -H 'Content-Type: application/proto' --data-binary '' "$url") == 404 ]]

check_view() {
  for _ in {1..28}; do
    if request -H "X-Telemetry-Proxy-Token: $service" -H 'Content-Type: application/proto' -H 'Connect-Protocol-Version: 1' --data-binary '' "$url" |
      protoc --decode=telemetry.v1.Snapshot proto/telemetry.proto > "$dir/snapshot" &&
      awk -v stale="$1" -v missing="$2" -v incomplete="${3:-$2}" -v after="${4:-0}" \
          -v expiry="$((t+40))" -v first="$old" -v last="$((t-121))" '
        $1 == "cutoff_unix:" {cutoff=$2}
        $1 == "seconds:" {w=$2}
        $1 == "operation:" {timing=1; edge=($2=="\"expires\""); if(edge) seen[w]++}
        $1 == "errors" {timing=0; edge=0; groups++}
        $1 == "gauges" {gauges++}
        $1 == "first_unix:" {earliest=$2}
        $1 == "errors_incomplete:" {gap=$2}
        $1 == "last_unix:" && !gauges {latest=$2}
        edge && ($1 == "count:" || $1 == "p99_us:") {next}
        $1 == "count:" {gsub(/"/,"",$2); if(timing) n[w]=$2; else total=$2}
        $1 == "p99_us:" {p[w]=$2}
        $1 == "sample_unix:" {ts=$2}
        $1 == "exception_message:" && $2 == "\"latest\"" {samples++}
        $1 == "frames:" && $2 == "\"frame1\"" {frames++}
        $1 == "stale:" {s=$2}
        $1 == "samples_unavailable:" {m=$2}
        function ok(w, count, p99) { return n[w]==count && p[w]>=p99*.95 && p[w]<=p99*1.05 }
        END {
          windows=ok(300,1,1000000) && ok(3600,100,100000) && ok(86400,10000,10000)
          boundary=(seen[300]+0==(cutoff<expiry) && gauges+0==seen[300]+0 && seen[3600]==1 && seen[86400]==1)
          errors=(groups==1 && total==87 && earliest==first && latest==last && ts==last && samples==1 && frames==1)
          exit !(cutoff>after && windows && boundary && s==stale && m==incomplete && gap==incomplete && (missing=="true" ? groups==0 : errors))
        }' "$dir/snapshot"
    then echo "All windows passed with stale=$1, missing errors=$2, incomplete=${3:-$2}"; return; fi
    sleep 1
  done
  cat "$dir/snapshot"
  return 1
}

check_view false false
kill -TERM "$redis"; wait "$redis"; redis=''
check_view false true
start_redis
check_view false false
kill -TERM "$vm"; wait "$vm"; vm=''
check_view true false
start_metrics
check_view false false
# Lose one error write. Once Redis recovers, the collector must flag the gap
# without fabricating a row or discarding the groups already in storage.
kill -TERM "$redis"; wait "$redis"; redis=''
printf '%s\n' 'service: "fixture" failure { group_id: "lost" exception_type: "Timeout" exception_message: "" }' |
  protoc --encode=telemetry.v1.Report proto/telemetry.proto > "/dev/udp/127.0.0.1/$a"
check_view false true true "$(date +%s)"
start_redis
check_view false false true
