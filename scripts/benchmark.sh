#!/bin/sh
# Benchmark a running native collector and its local stores, without touching other deployments.
set -eu
cd "$(dirname "$0")/.."
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
[ -r web/.build/telemetry.pb ] || { echo "Run make web first" >&2; exit 1; }
if command -v lsof >/dev/null; then
  pid=$(lsof -nP -a -c unisonrt -iUDP:8125 -t || true)
else
  pid=$(pgrep -f 'unisonrt .*\.build/main\.uc$' || true)
fi
case "$pid" in
  ''|*[!0-9]*) echo 'Start a single local collector on UDP 8125 first' >&2; exit 1 ;;
esac
export LC_ALL=C
exec bun tests/benchmark.mjs "$pid"
