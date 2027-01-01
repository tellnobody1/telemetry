"use strict"

import assert from "node:assert/strict"

// Use the official client with protoc's original descriptors, independently of the dashboard.
import { create, createFileRegistry, fromBinary, toBinary } from "@bufbuild/protobuf"
import { FileDescriptorSetSchema } from "@bufbuild/protobuf/wkt"
import { Code, ConnectError, createClient } from "@connectrpc/connect"
import { createConnectTransport } from "@connectrpc/connect-web"
const registry = createFileRegistry(fromBinary(FileDescriptorSetSchema, await Bun.file(import.meta.dir + "/../.build/telemetry.pb").bytes()))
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
for (const [name, value, code] of [
  ["Connect-Protocol-Version", "2", Code.InvalidArgument],
  ["Connect-Timeout-Ms", "-1", Code.InvalidArgument],
  ["Connect-Content-Encoding", "gzip", Code.Unimplemented]
]) {
  const invalid = client((url, init) => {
    init.headers.set(name, value)
    return fetch(url, init)
  })
  await assert.rejects(invalid.watchSnapshots({}, { headers, timeoutMs: 5000 }).next(), wireError(code))
}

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
  const failure = { groupId: "read.timeout", exceptionType: "Timeout", exceptionMessage: "Wait\r\nexpired", frames: ["read", "调用"] }
  try {
    for (const payload of [
      { case: "failure", value: failure },
      { case: "gauge", value: { name: "workers.active", value: 7 } },
      { case: "timing", value: { operation: "charge", durationUs: 1000 } }
    ]) {
      assert(socket.send(toBinary(report, create(report, { service, payload })), Number(port), "127.0.0.1"))
    }
  } finally {
    socket.close()
  }

  let fresh = await read()
  while (!fresh.windows[0].timings.some(t => t.service === service) || !fresh.gauges.length) fresh = await read()
  assert(fresh.cutoffUnix > first.cutoffUnix)
  assert.equal(fresh.stale, false)
  assert.equal(fresh.gauges.length, 1)
  const [gauge] = fresh.gauges
  assert.equal(gauge.service, service)
  assert.equal(gauge.name, "workers.active")
  assert.equal(gauge.value, 7)
  assert(gauge.lastUnix >= first.cutoffUnix && gauge.lastUnix < fresh.cutoffUnix)
  const group = fresh.errors.find(error => error.service === service && error.groupId === failure.groupId)
  assert.equal(group?.count, "1")
  assert.equal(group.exceptionMessage, failure.exceptionMessage)
  assert.deepEqual(group.frames, failure.frames)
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
