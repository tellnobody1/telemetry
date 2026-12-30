"use strict"

import assert from "node:assert/strict"

// Use the official client with protoc's original descriptors, independently of the dashboard.
const web = import.meta.dir + "/../web"
const load = name => import(Bun.resolveSync(name, web))
const { create, createFileRegistry, fromBinary, toBinary } = await load("@bufbuild/protobuf")
const { FileDescriptorSetSchema } = await load("@bufbuild/protobuf/wkt")
const { Code, ConnectError, createClient } = await load("@connectrpc/connect")
const { createConnectTransport } = await load("@connectrpc/connect-web")
const registry = createFileRegistry(fromBinary(FileDescriptorSetSchema, await Bun.file(web + "/.build/telemetry.pb").bytes()))
const dashboard = registry.getService("telemetry.v1.Dashboard")
const report = registry.getMessage("telemetry.v1.Report")
const [port, service] = Bun.argv.slice(2)
const baseUrl = "http://127.0.0.1:" + port
const headers = { "X-Telemetry-Proxy-Token": service }
const client = request => createClient(dashboard, createConnectTransport({ baseUrl, useBinaryFormat: true, fetch: request }))

const endpoint = baseUrl + "/telemetry.v1.Dashboard/WatchSnapshots"
async function status(extra, type) {
  const response = await fetch(endpoint, {
    method: "POST", headers: { ...extra, "Content-Type": type, "Connect-Protocol-Version": "1" },
    body: new Uint8Array(5), signal: AbortSignal.timeout(5000)
  })
  await response.body?.cancel()
  return response.status
}
assert.equal(await status({}, "application/connect+proto"), 404)
assert.equal(await status(headers, "application/proto"), 415)

const wireError = code => error => error instanceof ConnectError && error.isWireError && error.code === code
const malformed = client((url, init) => fetch(url, { ...init, body: new Uint8Array([0, 0, 0, 0, 1]) }))
await assert.rejects(malformed.watchSnapshots({}, { headers, timeoutMs: 5000 }).next(), wireError(Code.InvalidArgument))

// Override only the server's deadline so a local timer cannot satisfy the assertion.
const deadline = ms => client((url, init) => {
  init.headers.set("Connect-Timeout-Ms", String(ms))
  return fetch(url, init)
}).watchSnapshots({}, { headers, timeoutMs: 5000 })
await assert.rejects(deadline(0).next(), wireError(Code.DeadlineExceeded))

let requests = 0
const live = client(async (url, init) => {
  requests++
  const response = await fetch(url, init)
  assert.match(response.headers.get("cache-control") ?? "", /no-store/)
  assert.equal(response.headers.get("content-length"), null)
  return response
})
const controller = new AbortController()
const stream = live.watchSnapshots({}, { headers, signal: controller.signal, timeoutMs: 65000 })
async function read() {
  const { done, value } = await stream.next()
  assert.equal(done, false, "stream ended unexpectedly")
  assert.deepEqual(value.windows.map(w => w.seconds), [300, 3600, 86400])
  return value
}

try {
  const first = await read()
  assert.equal(first.stale, false)
  const socket = await Bun.udpSocket({ hostname: "127.0.0.1", port: 0 })
  try {
    const payload = { case: "timing", value: { operation: "charge", durationUs: 1000 } }
    assert(socket.send(toBinary(report, create(report, { service, payload })), Number(port), "127.0.0.1"))
  } finally {
    socket.close()
  }

  let fresh = await read()
  while (!fresh.windows[0].timings.some(t => t.service === service)) fresh = await read()
  assert(fresh.cutoffUnix > first.cutoffUnix)
  assert.equal(fresh.stale, false)
  for (const window of fresh.windows) {
    assert.equal(window.timings.find(t => t.service === service && t.operation === "charge")?.count, "1")
  }
  assert.deepEqual(await client().getSnapshot({}, { headers, timeoutMs: 5000 }), fresh)

  // A second reader can join, get the cache and leave without affecting the first.
  const other = deadline(500)
  assert.deepEqual((await other.next()).value, fresh)
  await assert.rejects(other.next(), wireError(Code.DeadlineExceeded))

  console.log("stop")
  const stale = await read()
  assert.deepEqual(stale, { ...fresh, stale: true })
  console.log("restart")
  const recovered = await read()
  assert.equal(recovered.stale, false)
  assert(recovered.cutoffUnix > fresh.cutoffUnix)
  assert.equal(requests, 1)
  controller.abort()
  await assert.rejects(stream.next(), { code: Code.Canceled })
} finally {
  controller.abort()
}

const reconnected = deadline(500)
assert.equal((await reconnected.next()).value.stale, false)
await assert.rejects(reconnected.next(), wireError(Code.DeadlineExceeded))
