#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/fixture.sh"
# Older points count only toward error totals. Exercise both sides of the
# retention period, the latency cutoff and the common snapshot cutoff.
t=$(( $(date +%s) / 10 * 10 - 10 ))
old=$((364 * 86400))
bucket() {
  local labels="svc=\"fixture\",key=\"charge\",run=\"$2\"" time=$((t - $1))
  echo "telemetry_bin{$labels,bin=\"$3\"} $4 ${time}000"
  echo "telemetry_errors{$labels} $5 ${time}000"
  echo "telemetry_first{$labels} $((time-3)) ${time}000"
  echo "telemetry_last{$labels} $((time-1)) ${time}000"
}
request() { curl -fsS --noproxy '*' --max-time 5 "$@"; }
{
  bucket $((400 * 86400)) A 400 99999 900
  bucket "$old" A 400 99999 30
  bucket -300 B 400 99999 800
  bucket 86400 A 400 99999 40
  bucket 7200 A 213 9900 12
  bucket 120 B 319 1 1
  # This row must age out of the five-minute view during the outage tests.
  echo "telemetry_bin{svc=\"fixture\",key=\"expires\",run=\"A\",bin=\"0\"} 1 $((t-260))000"
} | request "$VM_WRITE_URL" --data-binary @-
# Late data and a safe replay of the same immutable interval.
for _ in 1 2; do
  bucket 1200 B 266 99 4 | request "$VM_WRITE_URL" --data-binary @-
done
# The latest available example can be much older than the last occurrence.
sample=$((t-old-1))
request "$VL_WRITE_URL?_stream_fields=source,svc" -H 'Content-Type: application/stream+json' --data-binary @- <<LOGS
{"source":"telemetry.v1","svc":"fixture","key":"charge","_time":"$sample","sample":"$sample","kind":"Timeout","detail":"sample","frames":"[]","_msg":"Timeout"}
LOGS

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
      awk -v stale="$1" -v missing="$2" -v expiry="$((t+40))" -v first="$((t-old-3))" -v last="$((t-121))" -v sample="$sample" '
        $1 == "cutoff_unix:" {cutoff=$2}
        $1 == "seconds:" {w=$2}
        $1 == "operation:" {timing=1; edge=($2=="\"expires\""); if(edge) seen[w]++}
        $1 == "errors" {timing=0; edge=0; groups++}
        $1 == "first_unix:" {earliest=$2}
        $1 == "errors_incomplete:" {gap=$2}
        $1 == "last_unix:" {latest=$2}
        edge && ($1 == "count:" || $1 == "p99_us:") {next}
        $1 == "count:" {gsub(/"/,"",$2); if(timing) n[w]=$2; else total=$2}
        $1 == "p99_us:" {p[w]=$2}
        $1 == "sample_unix:" {ts=$2}
        $1 == "exception_message:" && $2 == "\"sample\"" {samples++}
        $1 == "stale:" {s=$2}
        $1 == "samples_unavailable:" {m=$2}
        function ok(w, count, p99) { return n[w]==count && p[w]>=p99*.95 && p[w]<=p99*1.05 }
        END {
          windows=ok(300,1,1000000) && ok(3600,100,100000) && ok(86400,10000,10000)
          boundary=(seen[300]+0==(cutoff<expiry) && seen[3600]==1 && seen[86400]==1)
          errors=(groups==1 && total==87 && earliest==first && latest==last && gap=="false")
          example=(missing=="true" ? (ts==0 && samples==0) : (ts==sample && samples==1))
          exit !(windows && boundary && errors && s==stale && m==missing && example)
        }' "$dir/snapshot"
    then echo "All windows passed with stale=$1 and missing samples=$2"; return; fi
    sleep 1
  done
  cat "$dir/snapshot"
  return 1
}

check_view false false
kill -TERM "$vl"; wait "$vl"; vl=''
check_view false true
start_logs
check_view false false
kill -TERM "$vm"; wait "$vm"; vm=''
check_view true false
start_metrics
check_view false false
