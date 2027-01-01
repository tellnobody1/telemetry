#!/usr/bin/env bash
# Manage only the background launcher started from this checkout.
set -euo pipefail
cd "$(dirname "$0")/.."
file=.build/collector.pid
launcher="$PWD/scripts/run.sh"
pid=''
if [[ -r $file ]]; then read -r pid < "$file" || true; fi
owned() {
  local command
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
  command=$(ps -ww -p "$pid" -o command=) || return 1
  [[ $command == "bun $PWD/.build/collector.mjs" || $command == "/bin/sh $launcher" ]]
}
url=http://127.0.0.1:8080
ready() {
  curl -fs --noproxy '*' --max-time 1 "$url/ready" >/dev/null
}
case "$1" in
  start)
    if ! owned; then
      if ready; then echo "$url is already in use" >&2; exit 1; fi
      export BIND_ADDR=127.0.0.1 UDP_PORT=8125 HTTP_PORT=8080
      unset VM_WRITE_URL VM_QUERY_URL REDIS_HOST REDIS_PORT
      nohup "$launcher" </dev/null >.build/collector.log 2>&1 &
      pid=$!
      echo "$pid" >"$file"
    fi
    for _ in {1..100}; do
      sleep 0.1
      if owned && ready; then echo "Dashboard at $url/ (pid $pid)"; exit; fi
      kill -0 "$pid" 2>/dev/null || break
    done
    echo 'Collector failed to start. Check .build/collector.log' >&2
    exit 1 ;;
  stop)
    if owned; then
      kill -TERM "$pid"
      for _ in {1..300}; do
        if ! owned; then rm -f "$file"; echo 'Collector drained'; exit; fi
        sleep 0.1
      done
      echo 'Collector is still shutting down' >&2
      exit 1
    fi ;;
  status)
    if owned && ready; then echo "Dashboard at $url/ (pid $pid)"
    else echo 'Background collector is not running'; fi ;;
  *) exit 2 ;;
esac
