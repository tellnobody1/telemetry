#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p .build/stores/data
cd .build/stores
dir=$PWD
metrics=v1.159.0
logs=v1.57.0

# SHA-256 digests of the official single-node release archives.
case "$(uname -sm)" in
  'Darwin arm64')
    platform=darwin-arm64
    metrics_sha=28b051ce15d757c5f51777ce8def711f203446ea10d907586ca956ee3057004c
    logs_sha=0e079cc83d77d805c8adbe0d377bb7a1a3b7e36db0aafe7f13a2506927c76dba ;;
  'Linux x86_64')
    platform=linux-amd64
    metrics_sha=0c618112363f0e9e98969f344e3d8f478a523a8e040eb87c386d9d722806127f
    logs_sha=f4f6b09eb65ce29570ab80db615c324192069be4eeed80f5db5077bd9ac4273c ;;
  'Linux aarch64'|'Linux arm64')
    platform=linux-arm64
    metrics_sha=84399116f791ab473fb3d9cf0185e8d6cd6f0d2a6cac4f4a251a4613fa04c67d
    logs_sha=896d1f0a13f9c40563e947548b113b842cc9d50e1280478cf85404ff7a02fb9b ;;
  *) echo "Unsupported platform: $(uname -sm)" >&2; exit 1 ;;
esac

install_store() {
  local repo=$1 name=$2 version=$3 sha=$4
  local archive="victoria-$name-$platform-$version.tar.gz"
  local target="${archive%.tar.gz}"
  if [[ -x $target ]]; then return; fi
  if [[ ! -f $archive ]]; then
    curl -fsSL --retry 2 "https://github.com/VictoriaMetrics/$repo/releases/download/$version/$archive" -o "$archive.part"
    mv "$archive.part" "$archive"
  fi
  if command -v sha256sum >/dev/null; then
    printf '%s  %s\n' "$sha" "$archive" | sha256sum -c -
  else
    printf '%s  %s\n' "$sha" "$archive" | shasum -a 256 -c -
  fi
  tar -xzf "$archive" "victoria-$name-prod"
  mv "victoria-$name-prod" "$target"
}

install_stores() {
  install_store VictoriaMetrics metrics "$metrics" "$metrics_sha"
  install_store VictoriaLogs logs "$logs" "$logs_sha"
}

# Never signal a process identified only by a port or a possibly stale PID.
owned() {
  [[ $pid =~ ^[1-9][0-9]*$ ]] &&
    [[ $(ps -ww -p "$pid" -o command=) == "$exe -storageDataPath=$dir/data/$name "* ]]
}

healthy() {
  curl -fs --noproxy '*' --max-time 1 "$url/health" >/dev/null
}

manage_store() {
  local name=$1 version=$2 port=$3
  shift 3
  local exe="$dir/victoria-$name-$platform-$version" url="http://127.0.0.1:$port"
  local pidfile="$name.pid" pid=''
  if [[ -f $pidfile ]]; then read -r pid < "$pidfile" || true; fi
  case "$action" in
    start)
      if ! owned; then
        if healthy; then echo "$url already in use" >&2; return 1; fi
        nohup "$exe" -storageDataPath="$dir/data/$name" -httpListenAddr="127.0.0.1:$port" \
          -inmemoryDataFlushInterval=1s "$@" < /dev/null > "$name.log" 2>&1 &
        pid=$!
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
    printf '%s\n' "$dir/victoria-metrics-$platform-$metrics" "$dir/victoria-logs-$platform-$logs"
    exit ;;
  start) install_stores ;;
  stop|status) ;;
  *) echo "Usage: $0 [install|paths|start|stop|status]" >&2; exit 2 ;;
esac
failed=0
# One immutable point per series and timestamp. Keep exact retries only once.
manage_store metrics "$metrics" 8428 -retentionPeriod=25h -dedup.minScrapeInterval=1ms -search.latencyOffset=1s -search.cacheTimestampOffset=1m
manage_store logs "$logs" 9428 -retentionPeriod=1M
exit "$failed"
