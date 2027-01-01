# Telemetry

Check current gauge values, see the most recent errors and compare tail latency across the last 5 minutes, 1 hour and 24 hours. A PureScript collector running on Bun receives Protobuf datagrams and publishes ten-second summaries. The PureScript dashboard subscribes to a ConnectRPC stream and receives each combined snapshot as soon as it is ready.

## Run locally

Use macOS on Apple Silicon or 64-bit Linux (x86-64 or ARM64). The build needs Bash, Make, curl, tar, Git, a SHA-256 utility, [Bun](https://bun.sh/) 1.5 and [protoc](https://protobuf.dev/installation/) 37 or newer with its standard includes. Install Redis 7.4 or newer with `redis-server` and `redis-cli` on your path. Integration tests also use jq. The first build requires network access.

```sh
make dev
```

Open [the dashboard](http://127.0.0.1:8080/). In another terminal, run `make demo` to send eight timing reports, one gauge and three instances of one error. Watch for `demo.checkout` after the current interval closes. Allow about 7–17 seconds for the interval to close and the data to become visible, plus query and network time. Delayed database writes may take another refresh.

Press Ctrl-C to flush the foreground collector, then run `make stop` to stop both databases. Alternatively, `make start` runs the whole stack in the background on the default loopback ports. Use `make status` to check it and `make stop` to drain the background collector and stop both databases. Their data stays under `.build/stores/data/` for the next run.

The collector and dashboard share a Spago workspace, pinned dependencies and generated Protobuf bindings. Bun installs the tools at the repository root and runs the bundled collector. Local development fetches the checksum-pinned VictoriaMetrics release into `.build/` and starts a dedicated Redis process on loopback port 6380. See [deployment](deploy/README.md) for the optional single-server Compose package, distributed Compose with Envoy and Kubernetes.

## Send a report

[telemetry.proto](proto/telemetry.proto) is the Edition 2026 contract for publishers. Send the raw serialization of one `telemetry.v1.Report` in each UDP datagram. There is no length prefix, handshake, acknowledgment or retry. For example, in Bash with UDP redirection enabled, these commands publish a 200 ms timing.

```bash
printf '%s\n' 'service: "checkout" timing { operation: "pay" duration_us: 200000 }' |
  protoc --encode=telemetry.v1.Report proto/telemetry.proto > /dev/udp/127.0.0.1/8125
```

- Limit the entire datagram to 1,200 bytes and check the private path MTU. Send exactly one timing, gauge or failure. Supply all singular fields, including an explicit zero duration, zero gauge value or empty exception message.
- Service, operation, gauge and group identifiers contain 1–96 ASCII letters, digits or characters from `-./:_`. Use stable names, never request IDs or dynamic URLs. Durations are unsigned 32-bit microseconds.
- A gauge carries an absolute integer from 0 to 4,294,967,295. For example, send `gauge { name: "workers.active" value: 3 }` with your service name. The clients drop values outside that range. Call `gauge("workers.active", 3)` in Java, Python or TypeScript and `Gauge("workers.active", 3)` in Go. Send periodically even when the value stays unchanged.
- An explicit error name such as `payment.timeout` is the group ID. Otherwise the publisher should derive a stable ID from the exception type and first application function. Normalize to the permitted alphabet and fit the limit. Exclude messages, request IDs and line numbers. The collector groups by service and ID.
- Include the exception type, message and up to three application frames. Redact sensitive text **before** sending. Shorten the sample if necessary while keeping the identifier stable. The server rejects invalid UTF-8, multiple payloads, malformed lengths, oversized packets and excessive frames. Unknown varint, fixed-width and length-delimited fields are skipped.

Use a trusted private network. Anyone who can reach UDP can submit reports under any service name. By default, anyone with HTTP access can read example text. Restrict both ports and the database endpoints. Use a reverse proxy for TLS and user authentication. UDP may lose, reorder or duplicate reports. Counts and percentiles describe accepted reports, including any duplicates delivered to the receiver.

### Java client

Run `make java` with JDK 25 and protoc 37.1. Add both `.build/java/telemetry-client.jar` and `.build/java/protobuf-java-4.37.1.jar` to your classpath. To integrate from a Git submodule, compile [the Java source](clients/java/src/main/java) alongside Java bindings generated from `proto/telemetry.proto` with the matching Protobuf runtime.

Share one thread-safe client per service. Close it at shutdown. The optional fourth argument limits stack frames to your package.

```java
import telemetry.client.Telemetry;

try (var telemetry = new Telemetry("checkout", "127.0.0.1", 8125, "com.example.")) {
    long start = System.nanoTime();
    try {
        pay();
    } catch (Exception error) {
        telemetry.failure("payment.failed", error);
        throw error;
    } finally {
        telemetry.timing("pay", System.nanoTime() - start);
    }
}
```

The client sends the exception type and up to three class, method and line references. `failure(group, error)` sends an empty message. Use `failure(group, error, message)` to include application text that you have already redacted. The client truncates the message at a UTF-8 character boundary within 240 bytes and shortens frames as needed to fit the datagram. The message never affects grouping.

Use `failure(group, exceptionType)` to forward a fixed type label from another runtime. This overload includes an explicit empty message and no frames.

Use fixed operation and error names. Invalid labels and negative timings are dropped. Durations are converted to whole microseconds and capped at the unsigned 32-bit maximum.

Each report runs a synchronous UDP send on a JDK 25 virtual thread, sharing one socket per client. At 128 concurrent sends, new reports are dropped. Stop your producers and call `close()` before the JVM exits. It rejects new reports, waits for all accepted sends even if the closing thread is interrupted, and closes the socket. This allows local sends to finish. UDP offers no delivery acknowledgement.

### Go client

Use the [Go module](clients/go) with Go 1.22 or later. For a local checkout, add a `replace` directive pointing `github.com/tellnobody1/telemetry/clients/go` at its directory and run `go mod tidy`. The package name is `telemetry`.

```go
client, err := telemetry.New("checkout", "127.0.0.1", 8125)
if err != nil {
    log.Print("Telemetry disabled")
}
defer client.Close()
start := time.Now()
err = pay()
client.Timing("pay", time.Since(start))
if err != nil {
    client.Failure("pay.failed", err)
}
```

A nil client does nothing. Failure samples contain the Go type and up to three caller frames. Error values are never formatted. The sender refreshes its UDP destination every minute and drains the queue on close.

### Python client

Add [clients/python](clients/python) to `PYTHONPATH` or copy `telemetry_client.py` alongside your application.

```python
from telemetry_client import Telemetry

with Telemetry("checkout", "127.0.0.1", package_prefix="shop.") as client:
    try:
        with client.time("pay"):
            pay()
    except Exception as error:
        client.failure("pay.failed", error)
        raise
```

`time` measures successful and failed attempts. Use `timing(operation, elapsed_ns)` for an existing nanosecond timer. Failures include the exception type and up to three matching traceback frames. Only pass the optional third argument to `failure` for an already redacted message. Closing waits up to one second for the worker to drain.

The Go and Python clients use only their standard libraries. Share one instance per service. Each uses a background sender with a queue of 128 reports. New reports are dropped when full. Invalid labels and negative durations are ignored. Both encode whole microseconds, capped at 4,294,967,295.

### Browser client

Import [the TypeScript client](clients/browser/index.ts) into your application. Browsers need an application-owned HTTP relay to reach the private UDP collector.

```ts
import { Telemetry } from "./clients/browser/index.ts"

const client = new Telemetry("/metrics")
const start = performance.now()
try {
    await pay()
    client.timing("pay", performance.now() - start)
} catch (error) {
    client.failure("pay.failed", "PaymentError")
    throw error
}
```

The client accepts elapsed milliseconds and sends a same-origin POST with an empty body and one `X-Telemetry-Report` header. Its value is `timing <operation> <duration_us>`, `gauge <name> <value>` or `failure <group> <type>`, with single spaces between fields. All names follow the label rules above. Requests omit the referrer, reject redirects and time out after five seconds. At four concurrent requests, new reports are dropped.

Authenticate the relay like the rest of the application. Allow only known names and unsigned 32-bit durations or gauge values. Set the service on the server, use a UDP client to send one report and respond with HTTP 204. For example, the Java client accepts `timing(operation, micros * 1000L)`, `gauge(name, value)` and `failure(group, exceptionType)`. Keep the collector private and never forward arbitrary browser text.

## How the numbers work

Each process aggregates by receive time in half-open ten-second intervals. For a noon cutoff the short view contains reports from 11:55:00 up to, but excluding, 12:00:00. VictoriaMetrics stores the interval end for timing bins and collector health. All three latency windows and gauges share the same cutoff. Error rows show the current state in Redis at refresh time. The collector waits seven seconds for storage visibility, then refreshes one shared snapshot per backend.

The dashboard opens one `WatchSnapshots` server stream (`application/connect+proto`). It receives the current snapshot when available and another on every refresh, including idle intervals and stale results. Slow readers skip intermediate snapshots. On disconnection or 30 seconds of silence the browser marks retained data stale and reconnects automatically. Retries back off from one to ten seconds. The unary `GetSnapshot` RPC (`application/proto`) remains available for one-off reads. Both methods use the same cache and [Protobuf contract](proto/telemetry.proto).

**Latency.** Positive durations use 16 logarithmic bins per factor of two. Zero has its own bin. VictoriaMetrics sums counts by service, operation and bin across all collectors and matching intervals. The collector selects rank `ceil(0.99 × count)` from those totals and returns the rounded geometric bin center. This keeps the estimate within ±5% of the received values, even with unequal collector volumes. Empty windows omit the timing. Raw durations never enter storage.

Double-click the dashboard background to switch between light and dark themes. The dashboard saves your choice in the browser’s local storage and defaults to light if no saved theme is available.

The dashboard rounds p99 down to whole microseconds below 1 ms, milliseconds below 1 s and seconds from 1 s onward. It highlights values below 300 ms in green, from 300 ms up to 3 s in yellow and 3 s or more in red. After the first snapshot, only new or changed durations fade in place. The dashboard skips this transition when reduced motion is enabled.

The dropdown next to **p99 latency** defaults to **All**. Choose **≥ 300 ms** for yellow or red values or **≥ 3 s** for red only. If any window matches, the whole row stays visible for comparison. The filter stays active across live updates and leaves the Errors table unchanged.

The p99 table starts in alphabetical order by operation, then service. Click a time window to show the highest p99 first, using the unrounded values. Ties keep alphabetical order and missing values come last. Click **Operation** to restore the default order. Clicking the active column again leaves the order unchanged. The selected sort stays active across filters and live updates.

**Gauges.** Each collector keeps the last reading per service and name in each interval. VictoriaMetrics stores that reading at the end of its receive second so that right-inclusive queries respect the cutoff. The dashboard shows the latest reading across collectors. Equal-second ties across collectors use stable run order. Use one publisher per service and gauge name. A zero replaces the previous value. The dashboard marks readings older than 60 seconds at the cutoff stale and removes them after five minutes without updates.

The dropdown next to **Gauges** defaults to **All**. Select **> 0** to hide zero readings. This filter stays active across live updates and works independently of the latency filter.

**Errors.** Redis keeps one hash per service and error group. Its count starts at the first occurrence and keeps growing while the group is active. Every new last-seen timestamp moves expiry to 31 days after that occurrence. After 31 days of inactivity Redis deletes the group. The next occurrence starts a new count. Expanding a row shows the first occurrence and the latest redacted exception type, message and up to three frames.

Every ten seconds each collector sends a count and timestamps for each group it saw. The [Redis update](backend/record.lua) adds counts atomically across collectors. It keeps the earliest timestamp and only replaces the example when last seen advances. Each collector writes in order and gets a unique run ID. Redis remembers the newest interval per run on the group to ignore duplicate writes. These fields also expire after 31 days. The dashboard sorts `Snapshot.errors` by last seen, newest first.

**Cost.** Each interval holds at most 8,192 timing bins, gauges and error groups combined. At capacity, the collector drops new keys and marks the affected data incomplete. Keep names stable. Each backend refreshes its shared snapshot every ten seconds, even with no connected dashboard. It reads five minutes of gauges and up to a day of timing bins and scans the current error keys in batches. Redis stores the latest state per group with no event history to aggregate.

**Failure handling.** Arrival, idle intervals, successful writes and graceful exits let readers reconstruct timing coverage. A crash can lose the open interval. Writes have a timeout and no durable retry queue. During a Redis outage the dashboard marks errors unavailable and continues refreshing latency. After losing error writes, a running collector publishes a 31-day coverage warning when Redis recovers. If it stops first, that warning can be lost. A metrics outage marks the previous snapshot stale.

## Configuration

`make build` compiles both components. `make backend` bundles the collector and its Redis script into `.build/collector.mjs`. `make run` runs the collector against existing databases. Use `make web` to rebuild just the static assets. The local server serves them directly. The deployment packages use Caddy for the same origin.

| Environment variable | Local default |
| --- | --- |
| `BIND_ADDR` | `127.0.0.1` |
| `UDP_PORT` | `8125` |
| `HTTP_PORT` | `8080` |
| `TELEMETRY_PROXY_TOKEN` | Empty. If set, the proxy must supply this value in `X-Telemetry-Proxy-Token` for all requests except `GET /ready`. |
| `COLLECTOR_ID` | `local`, with a random suffix per run |
| `VM_WRITE_URL` | `http://127.0.0.1:8428/api/v1/import/prometheus` |
| `VM_QUERY_URL` | `http://127.0.0.1:8428/api/v1/query` |
| `REDIS_HOST` | `127.0.0.1` |
| `REDIS_PORT` | `6380` |

Use complete VictoriaMetrics endpoint URLs without query strings. Keep `-retentionPeriod=25h` for timing bins and collector health, with `-dedup.minScrapeInterval=1ms` to deduplicate identical replays.

Point all collectors at the same dedicated Redis instance on a trusted private network. Redis uses a persistent volume and append-only storage with a one-second sync interval. The collector uses plain TCP without authentication. The native setup binds both stores to loopback. The PureScript collector reads the existing Redis hashes and VictoriaMetrics series. Keep both stores and their data when replacing the collector. See [deployment and upgrades](deploy/README.md#retention-and-upgrades).

## Adding a server stream

Declare an RPC returning `stream` in the contract and run `make proto` to regenerate the shared PureScript methods. Use the generated method path in [the HTTP router](backend/src/Http.purs). Validate one framed request, produce one response per stream pull and end with a Connect terminal envelope. Use cancellable waits like [the snapshot subscription](backend/src/Snapshots.purs) so a disconnect or deadline releases the reader.

Call `Connect.Client.serverStream` with the generated method, input and a callback for each result. Cancel the subscription fiber to abort the request. The client supports uncompressed binary envelopes smaller than 64 MiB.

## Verification

| Command | Evidence |
| --- | --- |
| `make test` | Normal and optimized PureScript builds, protoc report and snapshot fixtures, Connect framing, UDP validation, Redis decoding, p99 boundaries, capacity and coverage |
| `make test-java` | Java UDP client, Protobuf field presence, duration limits, redaction, UTF-8 truncation and shutdown |
| `make test-go`, `make test-python` | Loopback UDP reports checked against the schema with protoc, limits, redaction and shutdown |
| `make test-browser` | HTTP relay format, duration conversion, privacy, concurrency and failed requests |
| `make integration` | Disposable native databases and collectors on loopback, latency windows, lifetime error counts and inactivity expiry, independent collectors, late and repeated writes, Redis restart with an empty metrics store, stale results, a crash, graceful drain and streaming interoperability with the official Connect-Web client |
| `make demo` | End-to-end UDP and browser check on a running development server |
| `make benchmark` | Five short synthetic workloads on the running default local service. Reports rate, sent and observed counts, process CPU and RSS, disk use, query times and dashboard lag. Use a disposable development instance. |
| `make check-deploy` | Offline rendering of both Compose configurations and Kubernetes resources with Docker Compose and kubectl |

`GET /ready` checks local readiness. The dashboard reports actual data coverage separately. See [the deployment checks](deploy/README.md) for testing a fixed UDP socket through a routing change. For a capacity assessment, measure VictoriaMetrics disk growth over 25 hours, Redis memory per active group and append-only file size during rewrites. A short benchmark cannot establish a throughput limit or steady disk usage.
