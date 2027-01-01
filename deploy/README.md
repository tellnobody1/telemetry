# Deployment

Run these commands from the repository root. Local development uses the [root Makefile](../Makefile). Deployment requires Linux containers. The browser gets the built files from Caddy and opens a same-origin ConnectRPC stream at `/telemetry.v1.Dashboard/WatchSnapshots`. A GET to `/ready` checks the collector.

Use trusted private networks. These examples provide no TLS or application authentication. Restrict UDP input and HTTP dashboard access to approved sources. For published Docker ports, enforce restrictions [where forwarded container traffic is filtered](https://docs.docker.com/engine/network/firewall-iptables/). Synchronize host clocks.

## Error history

`Snapshot.errors` replaces `Window.errors`. Update the backend and web assets together and regenerate any other dashboard clients. The UDP contract is unchanged.

Keep a dedicated persistent directory for error totals. Containers use `/data/errors` by default. Mount it read/write for UID and GID 1000. All collectors in one installation must see the same files and support atomic file replacement. Totals and first and last timestamps never expire. Exception examples follow VictoriaLogs retention. Back up the directory, monitor its size and expand the volume as needed. Deleting it loses the cumulative history.

On the first upgrade, drain all old collectors and wait until their final interval is visible in VictoriaMetrics and older than the snapshot cutoff (at least 20 seconds after the drain). Start the new collectors with the same metrics store and an empty history directory. The first complete read imports all still-queryable old error counts into `import.seed`. Partial imports retry. Later starts reuse that file. Expired data cannot be recovered. Avoid running old writers after the import.

## Single server

To embed the collector and dashboard together behind an existing reverse proxy,
build the combined image directly from a checkout with Docker BuildKit.

```sh
docker build --target from-source -t telemetry:combined .
```

This target builds both components inside Docker. Configure the four store URLs
as in [compose.yaml](compose.yaml) and mount a persistent volume at
`/data/errors`. Send private UDP traffic to port 8125 and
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

Use Docker Compose 2.23.1 or later. Build the Unison program and browser bundle before the container images.

```sh
make build
docker compose -f deploy/compose.yaml up -d --build
curl -fsS --retry 30 --retry-delay 1 --retry-connrefused http://127.0.0.1:8090/ready
bun deploy/route-test.mjs 127.0.0.1 http://127.0.0.1:8090
```

The collector receives UDP on port 8125. Open [the dashboard](http://127.0.0.1:8090). Both ports bind to loopback by default. Set `TELEMETRY_BIND` to a host's private IPv4 address before running Compose for remote access. Database ports stay inside the Compose network. `docker compose -f deploy/compose.yaml down` preserves all three named volumes.

## Distributed deployments

Each collector gets a fresh run identity at startup. The host IP or pod name prefixes that identity for diagnostics. Health checks discover working routes. Collector announcements, ten-second summaries and shutdown records independently determine dashboard coverage.

Both packages start with two independent shards per database. [VictoriaMetrics](https://docs.victoriametrics.com/victoriametrics/cluster-victoriametrics/) uses separate insert and select gateways on tenant 0. [VictoriaLogs](https://docs.victoriametrics.com/victorialogs/cluster/) runs both gateway roles in one process per replica. The four backend endpoint settings include full paths. The gateway lists refer to all storage nodes, including temporarily offline ones.

Each shard has persistent storage and a 25-hour retention setting. The latency table covers up to 24 hours. The error table uses the shared history directory. Old files can remain until partition cleanup. Storage has no replication. Losing a shard can leave missing results, and losing its disk can permanently lose its data. Preserve storage identities and volumes across restarts. Adding collectors requires no change to the storage node lists.

### Docker Compose and Envoy on Linux hosts

Use two Linux hosts with routable private addresses. Run a separate Compose project on each host. The example uses `10.20.0.11` and `10.20.0.12`. Give `telemetry-collectors.internal` a private DNS A record for each collector host. Ensure the Docker network on each host can resolve all the records and reach all published peer addresses, including its own.

| Destination | Allow from |
| --- | --- |
| UDP 8125 and TCP 8090 on each host | Approved publishers and viewers respectively |
| UDP 18125 and TCP 18080 on each host | Envoy peers only |
| TCP 8400, 8401 and 9428 on both storage hosts | Cluster peers only |

Build on each host or transfer the two local images to each Docker engine. All hosts must use compatible architectures.

```sh
make build
docker build -t telemetry:local .
docker build -f deploy/web.Dockerfile -t telemetry-web:local .
cp -n deploy/cluster/example.env deploy/cluster/.env
```

Mount a shared filesystem on every collector host and set `ERROR_HISTORY_DIR` in `deploy/cluster/.env` to the existing directory on that mount. Set `NODE_IP` to that host's address. Keep `STORE_A`, `STORE_B` and `COLLECTORS_DNS` identical everywhere. Set `COMPOSE_PROFILES=storage` on the two storage hosts only. Start the two storage hosts before adding extra collector hosts.

```sh
docker compose --env-file deploy/cluster/.env -f deploy/cluster/compose.yaml up -d
curl -fsS --retry 30 --retry-delay 1 --retry-connrefused http://10.20.0.11:8090/ready
```

To add a collector, start the same project with `COMPOSE_PROFILES=` on another host and add its A record. To retire it, remove the record, wait for DNS and proxy convergence, then stop the backend gracefully. Keep both storage profiles running.

[Envoy](https://www.envoyproxy.io/docs/envoy/latest/configuration/listeners/udp_filters/udp_proxy/#load-balancing-and-unhealthy-host-handling) refreshes DNS and checks HTTP readiness even for UDP targets. Each packet goes to one healthy backend. Each dashboard stream stays on one collector until it ends. On reconnect the proxy can choose another healthy collector. The pinned Envoy version warns about the UDP `cluster` option. Its replacement matcher is marked experimental. Revalidate before upgrading.

Point publishers at a reachable Envoy host. A publisher pinned to a failed **proxy host** needs a surviving entry point such as an independently managed private virtual IP. Collector failover assumes that the proxy receiving the datagrams remains reachable.

### Kubernetes

Use a cluster with at least two schedulable workers, a default storage class and a network provider that [enforces NetworkPolicy](https://kubernetes.io/docs/concepts/services-networking/network-policies/). The two StatefulSets request four 10 GiB persistent volumes in total. The error history claim needs a further 10 GiB with `ReadWriteMany` support. Set its `storageClassName` if the default class cannot provide shared storage. Adjust these requests for your workload before first use. The application and each gateway start with two replicas.

Build the same two application images as above. Load them onto every eligible worker, or set `newName` and `newTag` in [kustomization.yaml](kubernetes/kustomization.yaml) to private registry references accessible to those workers. Review the rendered resources and target context before deployment.

```sh
kubectl kustomize deploy/kubernetes
kubectl apply -k deploy/kubernetes
kubectl -n telemetry get pods,services,pvc
kubectl -n telemetry rollout status deployment/telemetry
kubectl -n telemetry port-forward service/telemetry 8090:8090
```

The private ClusterIP Service accepts UDP at `telemetry.telemetry.svc:8125` and HTTP at `http://telemetry.telemetry.svc:8090`. Namespace labels `telemetry-publish=true` and `telemetry-view=true` authorize publishers and viewers respectively. Apply these only to trusted namespaces. Port forwarding provides a local dashboard and pins it to one pod. Test UDP and failover from a permitted in-cluster client. External UDP delivery requires a private [UDP-capable load balancer](https://kubernetes.io/docs/reference/networking/service-protocols/#udp).

Scale the `telemetry` Deployment to add or remove collectors. Kubernetes updates the ready endpoints. A long-lived UDP flow can stay on a single pod when more replicas join. Measure failover with your network provider. Each storage StatefulSet has two named endpoints in [gateways.yaml](kubernetes/gateways.yaml). Changing the shard count requires coordinated changes to those lists.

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
4. Stop one storage shard at a time while its gateway still lists it. Check for partial or unavailable results and restore the **same volume**. Repeat independently for metrics and logs. Confirm that losing samples leaves the total count and last-seen time visible for each error group. Confirm the count persists when the collector restarts and the diagnostic points expire.
