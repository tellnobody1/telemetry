#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p .build/stores/data
cd .build/stores
dir=$PWD
metrics=v1.159.0
redis=$(command -v redis-server || true)

# SHA-256 digests of the official single-node VictoriaMetrics archives.
case "$(uname -sm)" in
  'Darwin arm64')
    platform=darwin-arm64
    metrics_sha=28b051ce15d757c5f51777ce8def711f203446ea10d907586ca956ee3057004c ;;
  'Linux x86_64')
    platform=linux-amd64
    metrics_sha=0c618112363f0e9e98969f344e3d8f478a523a8e040eb87c386d9d722806127f ;;
  'Linux aarch64'|'Linux arm64')
    platform=linux-arm64
    metrics_sha=84399116f791ab473fb3d9cf0185e8d6cd6f0d2a6cac4f4a251a4613fa04c67d ;;
  *) echo "Unsupported platform: $(uname -sm)" >&2; exit 1 ;;
esac

vm="$dir/victoria-metrics-$platform-$metrics"

install_stores() {
  if [[ -z $redis ]] || ! command -v redis-cli >/dev/null ||
      [[ ! $("$redis" --version) =~ v=([0-9]+)\.([0-9]+) ]] ||
      (( BASH_REMATCH[1] < 7 || (BASH_REMATCH[1] == 7 && BASH_REMATCH[2] < 4) )); then
    echo 'Install Redis 7.4 or newer with redis-server and redis-cli on PATH.' >&2
    return 1
  fi
  local archive="victoria-metrics-$platform-$metrics.tar.gz"
  if [[ -x $vm ]]; then return; fi
  if [[ ! -f $archive ]]; then
    curl -fsSL --retry 2 "https://github.com/VictoriaMetrics/VictoriaMetrics/releases/download/$metrics/$archive" -o "$archive.part"
    mv "$archive.part" "$archive"
  fi
  if command -v sha256sum >/dev/null; then
    printf '%s  %s\n' "$metrics_sha" "$archive" | sha256sum -c -
  else
    printf '%s  %s\n' "$metrics_sha" "$archive" | shasum -a 256 -c -
  fi
  tar -xzf "$archive" victoria-metrics-prod
  mv victoria-metrics-prod "$vm"
}

# Never signal a process identified only by a port or a possibly stale PID.
owned() {
  [[ $pid =~ ^[1-9][0-9]*$ ]] &&
    [[ $(ps -ww -p "$pid" -o command=) == "$exe $identity "* ]]
}

healthy() {
  if [[ $name == redis ]]; then
    [[ $(env -u REDISCLI_AUTH redis-cli -h 127.0.0.1 -p "$port" --raw PING 2>/dev/null) == PONG ]]
  else
    curl -fs --noproxy '*' --max-time 1 "$url/health" >/dev/null
  fi
}

manage_store() {
  local name=$1 exe=$2 port=$3
  shift 3
  local url="http://127.0.0.1:$port" identity="-storageDataPath=$dir/data/$name"
  if [[ $name == redis ]]; then
    # Preserve the executable and checkout-specific data path for owned().
    identity="--dir $dir/data/redis"
    url="redis://127.0.0.1:$port"
    set -- --dir "$dir/data/redis" --set-proc-title no --bind 127.0.0.1 --port "$port" "$@"
  else
    set -- "$identity" -httpListenAddr="127.0.0.1:$port" -inmemoryDataFlushInterval=1s "$@"
  fi
  local pidfile="$name.pid" pid=''
  if [[ -f $pidfile ]]; then read -r pid < "$pidfile" || true; fi
  case "$action" in
    start)
      if ! owned; then
        if [[ $name == metrics ]] && healthy; then echo "$url already in use" >&2; return 1; fi
        mkdir -p "$dir/data/$name"
        # Put background stores in their own process groups. Ctrl-C must
        # reach the foreground collector while both stores can still write.
        if [[ -t 0 ]]; then set -m; fi
        nohup "$exe" "$@" < /dev/null > "$name.log" 2>&1 &
        pid=$!
        set +m
        printf '%s\n' "$pid" > "$pidfile"
      fi
      for _ in {1..100}; do
        sleep 0.1
        if owned && healthy; then echo "$name ready at $url (pid $pid)"; return; fi
        kill -0 "$pid" 2>/dev/null || break
      done
      echo "$name failed to start. Check $dir/$name.log" >&2
      return 1 ;;
    stop)
      if ! owned; then echo "$name is not running under this script"; return; fi
      kill -TERM "$pid"
      for _ in {1..150}; do
        if ! owned; then rm -f "$pidfile"; echo "$name stopped"; return; fi
        sleep 0.1
      done
      echo "$name has not stopped" >&2
      return 1 ;;
    status)
      if owned && healthy; then echo "$name ready at $url (pid $pid)"
      else echo "$name unavailable"; failed=1; fi ;;
  esac
}

action=${1:-start}
case "$action" in
  install) install_stores; exit ;;
  paths)
    printf '%s\n' "$vm" "$redis"
    exit ;;
  start) install_stores ;;
  stop|status) ;;
  *) echo "Usage: $0 [install|paths|start|stop|status]" >&2; exit 2 ;;
esac
failed=0
# One immutable point per series and timestamp. Keep exact retries only once.
manage_store metrics "$vm" 8428 -retentionPeriod=25h -dedup.minScrapeInterval=1ms -search.latencyOffset=1s -search.cacheTimestampOffset=1m
manage_store redis "$redis" 6380 --appendonly yes --appendfsync everysec --save ""
exit "$failed"
