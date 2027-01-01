# Deployment

Run these commands from the repository root. Local development uses the [root Makefile](../Makefile). Deployment requires Linux containers. The browser gets the built files from Caddy and opens a same-origin ConnectRPC stream at `/telemetry.v1.Dashboard/WatchSnapshots`. A GET to `/ready` checks the collector.

Use trusted private networks. These examples provide no TLS or application authentication. Restrict UDP input and HTTP dashboard access to approved sources. For published Docker ports, enforce restrictions [where forwarded container traffic is filtered](https://docs.docker.com/engine/network/firewall-iptables/). Synchronize host clocks.

## Retention and upgrades

- Set `-retentionPeriod=25h` on VictoriaMetrics or every `vmstorage` node for timing bins, gauges and collector health. Latency windows remain 5 minutes, 1 hour and 24 hours. The dashboard shows the latest reading per service and gauge from the last five minutes.
- Upgrade collectors and the dashboard together before enabling gauge publishers. Earlier collectors cannot decode gauge reports. No store migration is needed for gauges.
- Point all collectors at one dedicated Redis instance. For each service and error group, Redis keeps the total since the first occurrence, first and last seen, and the latest redacted example. Each new occurrence renews the group’s 31-day lifetime. After 31 days of inactivity the group expires. A later occurrence starts a fresh count.

Redis uses a persistent volume at `/data` and an [append-only file](https://redis.io/docs/latest/operate/oss_and_stack/management/persistence/) with `appendfsync everysec`. Keep the volume across restarts. A crash can lose roughly one second of Redis writes. Losing the volume loses the error history unless you restore a backup. Size memory for active groups and disk for the append-only file and rewrites. Collectors need no persistent volume.

The PureScript collector runs on Bun and uses the existing Redis hashes, expiry rules and VictoriaMetrics series. Keep the stores and volumes running during a collector upgrade. Send SIGTERM and allow the collector to flush its current interval before replacing it. Deployments migrating from log-based storage still need to provision Redis first. Earlier logs are not imported into Redis.

## Single server

To embed the collector and dashboard together behind an existing reverse proxy,
build the combined image directly from a checkout with Docker BuildKit.

```sh
docker build --target from-source -t telemetry:combined .
```

This target builds both components inside Docker. Configure `VM_WRITE_URL`,
`VM_QUERY_URL`, `REDIS_HOST` and `REDIS_PORT` as in [compose.yaml](compose.yaml).
Send private UDP traffic to port 8125 and
proxy HTTP to port 8080. The web assets and RPC paths resolve relative to
the page. For a mount such as `/telemetry/`, redirect the bare prefix to the
trailing-slash URL and strip the prefix before forwarding. Authenticate the whole
mount, including POSTs to `telemetry.v1.Dashboard/WatchSnapshots` and
`telemetry.v1.Dashboard/GetSnapshot`.

Forward the stream over HTTP/1.1 to the collector. Disable response buffering
for `WatchSnapshots` and allow long-lived responses. A snapshot normally
arrives every ten seconds. Allow more than 30 seconds of upstream idle time.
After deployment check that the cutoff advances on the open page and that
one POST remains open across several updates. The unary `GetSnapshot` route
is still used by probes.

If callers could reach the collector directly, set `TELEMETRY_PROXY_TOKEN` to a
random secret and have the trusted proxy overwrite `X-Telemetry-Proxy-Token` with
that value after authentication. Missing or incorrect tokens get a 404.
`GET /ready` stays available to health checks. Keep the collector private.

### Standalone Compose

Use Docker Compose 2.23.1 or later. Build the PureScript collector and dashboard bundles before the container images.

```sh
make build
docker compose -f deploy/compose.yaml up -d --build
curl -fsS --retry 30 --retry-delay 1 --retry-connrefused http://127.0.0.1:8090/ready
bun deploy/route-test.mjs 127.0.0.1 http://127.0.0.1:8090
```

The collector receives UDP on port 8125. Open [the dashboard](http://127.0.0.1:8090). Both ports bind to loopback by default. Set `TELEMETRY_BIND` to a host's private IPv4 address before running Compose for remote access. Database ports stay inside the Compose network. `docker compose -f deploy/compose.yaml down` preserves both named volumes.

## Distributed deployments

Each collector gets a fresh run identity at startup. The host IP or pod name prefixes that identity for diagnostics. Health checks discover working routes. Collector announcements, ten-second summaries and shutdown records independently determine dashboard coverage.

Both packages use two [VictoriaMetrics](https://docs.victoriametrics.com/victoriametrics/cluster-victoriametrics/) storage shards and separate insert and select gateways on tenant 0. The metrics URLs include full paths. The gateway lists refer to all metrics storage nodes, including temporarily offline ones. Every collector connects directly to the same Redis server on TCP 6379. Redis runs without authentication or TLS in these examples. Restrict access to trusted collectors.

Storage has no replication. Losing a metrics shard can leave missing results. A Redis outage affects error reporting across all collectors. Preserve storage identities and volumes across restarts. Adding collectors requires no change to the storage node lists.

### Docker Compose and Envoy on Linux hosts

Use two Linux hosts with routable private addresses. Run a separate Compose project on each host. The example uses `10.20.0.11` and `10.20.0.12`. Give `telemetry-collectors.internal` a private DNS A record for each collector host. Ensure the Docker network on each host can resolve all the records and reach all published peer addresses, including its own.

| Destination | Allow from |
| --- | --- |
| UDP 8125 and TCP 8090 on each host | Approved publishers and viewers respectively |
| UDP 18125 and TCP 18080 on each host | Envoy peers only |
| TCP 8400 and 8401 on both metrics storage hosts | Cluster peers only |
| TCP 6379 on the Redis host | Collector hosts only |

Build on each host or transfer the two local images to each Docker engine. All hosts must use compatible architectures.

```sh
make build
docker build -t telemetry:local .
docker build -f deploy/web.Dockerfile -t telemetry-web:local .
cp -n deploy/cluster/example.env deploy/cluster/.env
```

Edit `deploy/cluster/.env` on each host. Set `NODE_IP` to that host’s address. Keep `STORE_A`, `STORE_B`, `REDIS_HOST` and `COLLECTORS_DNS` identical everywhere. Set `REDIS_HOST` to the private IPv4 address of the single Redis host. The example binds port 6379 only to that address.

| Host | `COMPOSE_PROFILES` |
| --- | --- |
| `10.20.0.11` (first metrics shard and Redis) | `storage,redis` |
| `10.20.0.12` (second metrics shard) | `storage` |
| Additional collectors | Empty |

Start the Redis host first, then the second storage host and any extra collectors.

```sh
docker compose --env-file deploy/cluster/.env -f deploy/cluster/compose.yaml up -d
curl -fsS --retry 30 --retry-delay 1 --retry-connrefused http://10.20.0.11:8090/ready
```

To add a collector, start the same project with `COMPOSE_PROFILES=` on another host and add its A record. To retire it, remove the record, wait for DNS and proxy convergence, then stop the backend gracefully. Keep both metrics shards and Redis running.

[Envoy](https://www.envoyproxy.io/docs/envoy/latest/configuration/listeners/udp_filters/udp_proxy/#load-balancing-and-unhealthy-host-handling) refreshes DNS and checks HTTP readiness even for UDP targets. Each packet goes to one healthy backend. Each dashboard stream stays on one collector until it ends. On reconnect the proxy can choose another healthy collector. The pinned Envoy version warns about the UDP `cluster` option. Its replacement matcher is marked experimental. Revalidate before upgrading.

Point publishers at a reachable Envoy host. A publisher pinned to a failed **proxy host** needs a surviving entry point such as an independently managed private virtual IP. Collector failover assumes that the proxy receiving the datagrams remains reachable.

### Kubernetes

Use a cluster with at least two schedulable workers, a default storage class and a network provider that [enforces NetworkPolicy](https://kubernetes.io/docs/concepts/services-networking/network-policies/). The two StatefulSets request three 10 GiB persistent volumes, two for metrics and one for Redis. Adjust these requests for your workload before first use. Keep Redis at one replica. Only telemetry pods in the same namespace can connect to it. The application and each metrics gateway start with two replicas.

Build the same two application images as above. Load them onto every eligible worker, or set `newName` and `newTag` in [kustomization.yaml](kubernetes/kustomization.yaml) to private registry references accessible to those workers. Review the rendered resources and target context before deployment.

```sh
kubectl kustomize deploy/kubernetes
kubectl apply -k deploy/kubernetes
kubectl -n telemetry get pods,services,pvc
kubectl -n telemetry rollout status deployment/telemetry
kubectl -n telemetry port-forward service/telemetry 8090:8090
```

The private ClusterIP Service accepts UDP at `telemetry.telemetry.svc:8125` and HTTP at `http://telemetry.telemetry.svc:8090`. Namespace labels `telemetry-publish=true` and `telemetry-view=true` authorize publishers and viewers respectively. Apply these only to trusted namespaces. Port forwarding provides a local dashboard and pins it to one pod. Test UDP and failover from a permitted in-cluster client. External UDP delivery requires a private [UDP-capable load balancer](https://kubernetes.io/docs/reference/networking/service-protocols/#udp).

Scale the `telemetry` Deployment to add or remove collectors. Kubernetes updates the ready endpoints. A long-lived UDP flow can stay on a single pod when more replicas join. Measure failover with your network provider. The `vmstorage` StatefulSet has two named endpoints in [gateways.yaml](kubernetes/gateways.yaml). Changing the metrics shard count requires coordinated changes to those lists.

## Verification

```sh
deploy/check.sh
deploy/check.sh --proxies
kubectl kustomize deploy/kubernetes | kubeconform -strict -summary -kubernetes-version 1.34.0
```

The first command needs the Compose plugin and kubectl. The second adds jq and a local Docker engine to parse both proxy configurations in isolated containers. The third uses kubeconform with published schemas. None of these commands applies manifests.

Run the following against each **test deployment** from a permitted host with Bun and a completed `make web` build. Replace the addresses with the surviving proxy or the Kubernetes Service. Each invocation records a unique test service.

If reachable from the test client, set `VM_QUERY_URL` to the private VictoriaMetrics query endpoint. The probe then compares totals with persisted bins and checks that at least one collector from the first phase stopped receiving reports. Otherwise verify the collector change separately with the printed service name. The test leaves the infrastructure changes to the operator.

To identify the receiving host or pod, substitute the printed service name in this MetricsQL query. The `run` label includes its identity. Allow one full ten-second interval and a few seconds for visibility. In Kubernetes the first socket may only hit one pod, so drain that specific pod.

```promql
sum by (run, key) (sum_over_time(telemetry_bin{svc="route-test-REPLACE"}[5m]))
```

```sh
bun deploy/route-test.mjs 10.20.0.11 http://10.20.0.11:8090 1 drain
bun deploy/route-test.mjs 10.20.0.11 http://10.20.0.11:8090 16 drain
```

1. Keep the entry point running. During the 30-second transition, stop only the receiving backend with `docker compose --env-file deploy/cluster/.env -f deploy/cluster/compose.yaml stop backend` on that host, or drain the receiving Kubernetes pod. Confirm which collector received traffic before and after from the per-run counts. Restore the stopped backend with the same Compose command ending in `start backend` between runs.
2. The probe keeps the original sockets open, sends 1 ms timings and reports differences between sent and observed counts by phase. The latest summary can take an extra refresh to appear across shards. The probe waits for a fresh cutoff at least ten seconds past the last send and checks all three windows. Record transition losses separately. UDP offers no delivery guarantee.
3. In a separate drill, interrupt a collector without a graceful stop. Check for an incomplete window while surviving collectors keep updating. Restore the collector and confirm completed results from its previous run remain visible.
4. Stop one metrics shard at a time while its gateway still lists it. Check for partial or unavailable results and restore the **same volume**.
5. Record an error group’s count and last-seen time. Stop Redis, check for an error reporting warning, then restart Redis with the same volume. Verify that both collectors see the saved group and that new occurrences increase the same count.
