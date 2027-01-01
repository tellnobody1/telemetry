#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/fixture.sh"
export BENCH_CUTOFF=$(( $(date +%s) / 10 * 10 )) BENCH_GROUPS=${BENCH_GROUPS:-12}
[[ $BENCH_GROUPS =~ ^[1-9][0-9]*$ ]] || { echo "Expected a positive BENCH_GROUPS" >&2; exit 1; }

# Two collectors report each group in one ten-second interval every minute.
# Each contributes 2..6 errors. Replay every hundredth interval verbatim.
days=31
minutes=$((days*1440))
echo "$days days, 2 collectors, groups=$BENCH_GROUPS, $((minutes*2*BENCH_GROUPS)) summaries + $(((minutes+99)/100*2*BENCH_GROUPS)) replays"
for ((day=0; day<days; day++)); do
  awk -v day="$day" -v groups="$BENCH_GROUPS" -v start="$((BENCH_CUTOFF-days*86400))" '
    BEGIN {
      pattern = "{\"source\":\"telemetry.errors.v1\",\"svc\":\"demo-%d\",\"key\":\"timeout-%d\"," \
                "\"run\":\"node-%d\",\"_time\":\"%d\",\"n\":\"%d\"," \
                "\"first_seen\":\"%d\",\"last_seen\":\"%d\"," \
                "\"kind\":\"Timeout\",\"_msg\":\"Timeout\",\"detail\":\"node-%d\"," \
                "\"frames\":\"[\\\"Gateway.call\\\",\\\"Checkout.pay\\\"]\"}"
      for (i=day*1440; i<(day+1)*1440; i++) {
        t=start+i*60+50
        for (r=0; r<2; r++) for (k=0; k<groups; k++) {
          row=sprintf(pattern, k%3,k,r,t,2+(i+r)%5,t+1,t+7+r,r)
          print row
          if (i%100==0) print row
        }
      }
    }' | curl -fsS --noproxy '*' --max-time 60 -H 'Content-Type: application/stream+json' \
      --data-binary @- "$VL_WRITE_URL?_stream_fields=source,svc"
done
# Flush and reopen the disposable store before the first query.
kill -TERM "$vl"; wait "$vl"; vl=''
start_logs
.build/ucm/unison/unisonrt .build/monthly.uc > "$dir/times"
awk 'NR==1 {printf "First query %.2f ms\n", $1/1000}' "$dir/times"
tail -n +2 "$dir/times" | sort -n | awk '
  {ms[NR]=$1/1000}
  END {
    if (NR!=20) exit 1
    printf "20 repeat queries, median %.2f ms, p95 %.2f ms, max %.2f ms\n", (ms[10]+ms[11])/2, ms[19], ms[20]
  }'
