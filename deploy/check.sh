#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
case "${1:-}" in
  ""|--proxies) ;;
  *) echo 'Usage: deploy/check.sh [--proxies]' >&2; exit 2 ;;
esac

# Render only. Never use an operator's Docker context for deployment or contact Kubernetes.
unset COMPOSE_PROFILES NODE_IP STORE_A STORE_B REDIS_HOST COLLECTORS_DNS TELEMETRY_BIND
docker compose --env-file /dev/null -f compose.yaml config --quiet
cluster=(docker compose --env-file cluster/example.env -f cluster/compose.yaml)
"${cluster[@]}" config --quiet
NODE_IP=10.20.0.12 COMPOSE_PROFILES=storage "${cluster[@]}" config --quiet
COMPOSE_PROFILES="" "${cluster[@]}" config --quiet
kubectl kustomize kubernetes > /dev/null
echo 'Single-server, distributed Compose and Kubernetes manifests rendered'

if [[ ${1:-} == --proxies ]]; then
  config=$("${cluster[@]}" config --format json)
  envoy=$(jq -er '.services.envoy.image' <<< "$config")
  routes=$(jq -er '.configs.routing.content' <<< "$config")
  caddy=$(awk '/^FROM / { print $2 }' web.Dockerfile)
  docker run --rm --network none --entrypoint envoy "$envoy" --mode validate --config-yaml "$routes"
  docker run --rm --network none -i --user 1000:1000 "$caddy" caddy validate --config - --adapter caddyfile < Caddyfile
fi
