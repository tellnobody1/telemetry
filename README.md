# Telemetry

See the most recent errors first and compare tail latency across the last 5 minutes, 1 hour and 24 hours. A Unison service receives Protobuf datagrams and publishes ten-second summaries. The PureScript dashboard subscribes to a ConnectRPC stream and receives each combined snapshot as soon as it is ready.

## Run locally

Use macOS on Apple Silicon or 64-bit Linux (x86-64 or ARM64). The build needs Bash, Make, curl, tar, Git, a SHA-256 utility, [Bun](https://bun.sh/) 1.5 and [protoc](https://protobuf.dev/installation/) 37 or newer with its standard includes. Integration tests also use jq and pgrep. The first build requires network access.

```sh
make dev
```

Open [the dashboard](http://127.0.0.1:8080/). In another terminal, run `make demo` to send eight timing reports and three instances of one error. Watch for `demo.checkout` after the current interval closes. Allow about 7–17 seconds for the interval to close and the data to become visible, plus query and network time. Delayed database writes may take another refresh.

Press Ctrl-C to flush the foreground collector. Alternatively, `make start` runs the whole stack in the background on the default loopback ports. Use `make status` to check it and `make stop` to drain the background collector and stop both databases. Their data stays under `.build/stores/data/` for the next run.

Development runs directly on the host. The build fetches checksum-pinned Unison 2.0.2, VictoriaMetrics and VictoriaLogs releases into `.build/`. It keeps a separate Unison codebase there and installs PureScript tooling under `web/`. No system Unison installation, Docker daemon or Node.js runtime is required. See [deployment](deploy/README.md) for the optional single-server Compose package, distributed Compose with Envoy and Kubernetes.

## Send a report

[telemetry.proto](proto/telemetry.proto) is the Edition 2026 contract for publishers. Send the raw serialization of one `telemetry.v1.Report` in each UDP datagram. There is no length prefix, handshake, acknowledgment or retry. For example, in Bash with UDP redirection enabled, these commands publish a 200 ms timing.

```bash
printf '%s\n' 'service: "checkout" timing { operation: "pay" duration_us: 200000 }' |
  protoc --encode=telemetry.v1.Report proto/telemetry.proto > /dev/udp/127.0.0.1/8125
```

- Limit the entire datagram to 1,200 bytes and check the private path MTU. Send exactly one timing or failure. Supply all singular fields, including an explicit zero duration or empty exception message.
- Service, operation and group identifiers contain 1–96 ASCII letters, digits or characters from `-./:_`. Use stable operation names, never request IDs or dynamic URLs. Durations are unsigned 32-bit microseconds.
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

The client accepts elapsed milliseconds and sends a same-origin POST with an empty body and one `X-Telemetry-Report` header. Its value is `timing <operation> <duration_us>` or `failure <group> <type>`, with single spaces between fields. All names follow the label rules above. Requests omit the referrer, reject redirects and time out after five seconds. At four concurrent requests, new reports are dropped.

Authenticate the relay like the rest of the application. Allow only known names and unsigned 32-bit microsecond values. Set the service on the server, use a UDP client to send one report and respond with HTTP 204. For example, the Java client accepts `timing(operation, micros * 1000L)` and `failure(group, exceptionType)`. Keep the collector private and never forward arbitrary browser text.

## How the numbers work

Each process aggregates by receive time in half-open ten-second intervals. For a noon cutoff the short view contains reports from 11:55:00 up to, but excluding, 12:00:00. VictoriaMetrics stores the interval end for its right-inclusive queries. VictoriaLogs stores the interval start for its end-exclusive queries. All three latency windows and the monthly error totals share the same cutoff. The collector waits seven seconds for storage visibility, then refreshes one shared snapshot per backend.

The dashboard opens one `WatchSnapshots` server stream (`application/connect+proto`). It receives the current snapshot when available and another on every refresh, including idle intervals and stale results. Slow readers skip intermediate snapshots. On disconnection or 30 seconds of silence the browser marks retained data stale and reconnects automatically. Retries back off from one to ten seconds. The unary `GetSnapshot` RPC (`application/proto`) remains available for one-off reads. Both methods use the same cache and [Protobuf contract](proto/telemetry.proto).

**Latency.** Positive durations use 16 logarithmic bins per factor of two. Zero has its own bin. VictoriaMetrics sums counts by service, operation and bin across all collectors and matching intervals. Unison selects rank `ceil(0.99 × count)` from those totals and returns the rounded geometric bin center. This keeps the estimate within ±5% of the received values, even with unequal collector volumes. Empty windows omit the timing. Raw durations never enter storage.

Double-click the dashboard background to switch between light and dark themes. The dashboard saves your choice in the browser’s local storage and defaults to light if no saved theme is available.

The dashboard rounds p99 down to whole microseconds below 1 ms, milliseconds below 1 s and seconds from 1 s onward. It highlights values below 300 ms in green, from 300 ms up to 3 s in yellow and 3 s or more in red. After the first snapshot, only new or changed durations fade in place. The dashboard skips this transition when reduced motion is enabled.

The dropdown next to **p99 latency** defaults to **All**. Choose **≥ 300 ms** for yellow or red values or **≥ 3 s** for red only. If any window matches, the whole row stays visible for comparison. The filter stays active across live updates and leaves the Errors table unchanged.

**Errors.** VictoriaLogs holds one summary for each service and error group seen by a collector in a ten-second interval. It contains the count, first and last occurrence times and the latest example. The example includes the exception type, the sender’s redacted message and up to three frames. Expand a row to see the first occurrence and the example.

For the month ending at the cutoff, LogsQL counts distinct interval starts per service, group, collector run and interval count. Multiplying by the count and summing across runs gives the total. Replays of an immutable summary count once. The query also takes the earliest and latest timestamps and selects the example from the latest occurrence. The dashboard sorts `Snapshot.errors` by last seen, newest first. Groups disappear after a month without errors.

**Cost.** Each interval holds at most 8,192 timing bins and error groups combined. At capacity, the collector drops new keys and marks the affected data incomplete. Keep names stable. Each refresh queries up to a day of timing bins and a full month of error summaries. Exact replay detection uses memory proportional to the number of distinct summaries.

**Failure handling.** Each process gets a fresh run ID. Arrival, idle intervals, successful writes and graceful exits let readers reconstruct timing coverage. A crash can lose the open interval. Writes have a timeout and no durable retry queue. After a failed error write, a running collector retains the timestamp of the most recent loss and sends a coverage marker when writes resume. If it stops before recovery, that marker can be lost. A partial log query or coverage marker flags error totals as incomplete. During a logs outage the dashboard marks error data unavailable and continues refreshing latency. A metrics outage marks the previous snapshot stale.

## Configuration

`make build` compiles both components. `make run` runs the collector against existing databases. Use `make web` to rebuild just the static assets. The local server serves them directly. The deployment packages use Caddy for the same origin.

| Environment variable | Local default |
| --- | --- |
| `BIND_ADDR` | `127.0.0.1` |
| `UDP_PORT` | `8125` |
| `HTTP_PORT` | `8080` |
| `TELEMETRY_PROXY_TOKEN` | Empty. If set, the proxy must supply this value in `X-Telemetry-Proxy-Token` for all requests except `GET /ready`. |
| `COLLECTOR_ID` | `local`, with a random suffix per run |
| `VM_WRITE_URL` | `http://127.0.0.1:8428/api/v1/import/prometheus` |
| `VM_QUERY_URL` | `http://127.0.0.1:8428/api/v1/query` |
| `VL_WRITE_URL` | `http://127.0.0.1:9428/insert/jsonline` |
| `VL_QUERY_URL` | `http://127.0.0.1:9428/select/logsql/query` |

Use complete endpoint URLs without query strings. Keep VictoriaMetrics at `-retentionPeriod=25h` for timing bins and collector health, with `-dedup.minScrapeInterval=1ms` to deduplicate identical replays. Keep VictoriaLogs at `-retentionPeriod=1M` for error summaries. Its [month unit](https://github.com/VictoriaMetrics/VictoriaMetrics/blob/master/lib/flagutil/duration.go#L74-L88) represents a rolling 31 days.

Before restarting existing local stores with `make stop` and `make dev`, back up any history you need. Shorter retention makes older data eligible for deletion. Error totals start with the new summaries. Legacy samples lack counts, and the collector does not import historical error metrics. See [deployment and upgrades](deploy/README.md#retention-and-upgrades).

## Adding a server stream

Declare an RPC returning `stream` in the contract. In the corresponding POST route, pass the request size limit, decoder, encoder and handler to [`Connect.serverStream`](backend/connect.u). The handler sends each result through the supplied callback and returns `None` on success or a Connect error code on failure. The adapter handles framing and deadlines. Use interruptible waits such as `Threads.read` so a disconnect cancels the handler.

Run `make web` to regenerate the PureScript methods. Call `Connect.Client.serverStream` with the generated method, input and a callback for each result. Cancel the subscription fiber to abort the request. The client supports uncompressed binary envelopes smaller than 64 MiB.

## Verification

| Command | Evidence |
| --- | --- |
| `make test` | Connect framing, Unison decoder, monthly error bounds, log encoding, p99 boundaries, coverage, and normal and optimized PureScript builds against a protoc fixture |
| `make test-java` | Java UDP client, Protobuf field presence, duration limits, redaction, UTF-8 truncation and shutdown |
| `make test-go`, `make test-python` | Loopback UDP reports checked against the schema with protoc, limits, redaction and shutdown |
| `make test-browser` | HTTP relay format, duration conversion, privacy, concurrency and failed requests |
| `make integration` | Disposable native databases and collectors on loopback, latency windows, monthly error totals and examples, late and repeated writes, restart with an empty metrics store, stale results, two collectors, a crash, graceful drain and streaming interoperability with the official Connect-Web client |
| `make demo` | End-to-end UDP and browser check on a running development server |
| `make benchmark` | Five short synthetic workloads on the running default local service. Reports rate, sent and observed counts, process CPU and RSS, disk use, query times and dashboard lag. Use a disposable development instance. |
| `make benchmark-month` | Timed monthly error queries against disposable native VictoriaLogs, including replay detection, latest example selection and Unison decoding. |
| `make check-deploy` | Offline rendering of both Compose configurations and Kubernetes resources with Docker Compose and kubectl |

`GET /ready` checks local readiness. The dashboard reports actual data coverage separately. See [the deployment checks](deploy/README.md) for testing a fixed UDP socket through a routing change. For a capacity assessment, measure representative disk growth including background compaction and project it over each store’s retention period. A short benchmark cannot establish a throughput limit or steady disk usage.

### Monthly error benchmark

Run `make benchmark-month` for 12 groups or `make benchmark-month BENCH_GROUPS=48` for the larger workload. Two simulated collectors each produce one summary per group per minute over 31 days. Each summary represents two to six occurrences. Every hundredth interval is replayed. Each query checks the group count, per-group total of 357,120, first and last timestamps, and latest example.

Local results on an 8-core Apple M1 with 16 GiB of RAM and VictoriaLogs v1.57.0 are below. Times include the HTTP request and Unison decoding. The first query follows a store restart with the OS file cache intact. Median and p95 cover the next 20 sequential requests.

| Groups | Unique summaries | Replays | First | Median | p95 |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 89,280 | 894 | 35 ms | 22 ms | 25 ms |
| 12 | 1,071,360 | 10,728 | 376 ms | 301 ms | 435 ms |
| 48 | 4,285,440 | 42,912 | 814 ms | 834 ms | 1,089 ms |

All queries finished within the collector’s three-second request timeout. A second run with 12 groups measured 203 ms median and 222 ms p95. These measurements cover one reader on loopback. Concurrent collectors, larger messages and different numbers of active groups can change the result.
