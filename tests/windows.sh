#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/fixture.sh"
# Reproduce the reference distribution by inserting closed intervals. The
# outlier at 24h expires from latency. The older errors must still count.
t=$(( $(date +%s) / 10 * 10 - 10 ))
bucket() {
  local labels="svc=\"fixture\",key=\"charge\",run=\"$2\"" time=$((t-$1))
  echo "telemetry_bin{$labels,bin=\"$3\"} $4 ${time}000"
  echo "telemetry_errors{$labels} $5 ${time}000"
  echo "telemetry_first{$labels} $((time-3)) ${time}000"
  echo "telemetry_last{$labels} $((time-1)) ${time}000"
}
request() { curl -fsS --noproxy '*' --max-time 5 "$@"; }
{
  bucket 88200 A 400 99999 30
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
request "$VL_WRITE_URL?_stream_fields=source,svc" -H 'Content-Type: application/stream+json' --data-binary @- <<LOGS
{"source":"telemetry.v1","svc":"fixture","key":"charge","_time":"$((t-121))","sample":"$((t-121))","kind":"Timeout","detail":"sample","frames":"[]","_msg":"Timeout"}
LOGS

# Wait for the previous version's stored points before first startup.
for _ in {1..30}; do
  if request "$VM_QUERY_URL" --data-urlencode 'query=sum(sum_over_time(telemetry_errors[25h]))' --data 'nocache=1' |
     jq -e '.data.result[0].value[1] == "87"' >/dev/null; then break; fi
  sleep 0.5
done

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
      awk -v stale="$1" -v missing="$2" -v expiry="$((t+40))" -v last="$((t-121))" '
        $1 == "cutoff_unix:" {cutoff=$2}
        $1 == "seconds:" {w=$2}
        $1 == "operation:" {timing=1; edge=($2=="\"expires\""); if(edge) seen[w]++}
        $1 == "errors" {timing=0; edge=0; groups++}
        $1 == "last_unix:" {latest=$2}
        edge && ($1 == "count:" || $1 == "p99_us:") {next}
        $1 == "count:" {gsub(/"/,"",$2); if(timing) n[w]=$2; else total=$2}
        $1 == "p99_us:" {p[w]=$2}
        $1 == "exception_message:" && $2 == "\"sample\"" {samples++}
        $1 == "stale:" {s=$2}
        $1 == "samples_unavailable:" {m=$2}
        function ok(w, count, p99) { return n[w]==count && p[w]>=p99*.95 && p[w]<=p99*1.05 }
        END {
          windows=ok(300,1,1000000) && ok(3600,100,100000) && ok(86400,10000,10000)
          boundary=(seen[300]+0==(cutoff<expiry) && seen[3600]==1 && seen[86400]==1)
          exit !(windows && boundary && groups==1 && total==87 && latest==last && s==stale && m==missing && samples==(missing=="true"?0:1))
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
