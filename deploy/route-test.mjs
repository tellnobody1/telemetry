"use strict"

// Use the same descriptors as the browser. No SDK or separate generated code.
const web = import.meta.dir + "/../web"
const proto = name => import(Bun.resolveSync("@bufbuild/protobuf" + name, web))
const { create, createFileRegistry, fromBinary, toBinary } = await proto("")
const { FileDescriptorSetSchema } = await proto("/wkt")
const descriptors = await Bun.file(web + "/.build/telemetry.pb").bytes()
const registry = createFileRegistry(fromBinary(FileDescriptorSetSchema, descriptors))
const Report = registry.getMessage("telemetry.v1.Report")
const Snapshot = registry.getMessage("telemetry.v1.Snapshot")

const [host, url, senders = "1", mode = "smoke"] = Bun.argv.slice(2)
if (!host || !url || !/^[1-9][0-9]?$/.test(senders) || !["smoke", "drain"].includes(mode)) {
  console.error("Usage: bun deploy/route-test.mjs UDP_HOST DASHBOARD_URL [1..99] [smoke|drain]")
  process.exit(2)
}

const endpoint = new URL("/telemetry.v1.Dashboard/GetSnapshot", url)
const port = Number(Bun.env.UDP_PORT ?? 8125)
const service = "route-test-" + Date.now()
const windows = [300, 3600, 86400]
const phases = mode === "drain" ? ["before", "transition", "after"] : ["smoke"]
const phasesSent = new Map()

async function snapshot() {
  const response = await fetch(endpoint, {
    method: "POST",
    headers: { "Content-Type": "application/proto", "Connect-Protocol-Version": "1" },
    body: new Uint8Array(),
    signal: AbortSignal.timeout(15000)
  })
  if (!response.ok || !response.headers.get("Content-Type")?.startsWith("application/proto")) {
    throw new Error("Unexpected dashboard response " + response.status)
  }
  return fromBinary(Snapshot, new Uint8Array(await response.arrayBuffer()))
}

async function publish() {
  const [{ address }] = await Bun.dns.lookup(host, { family: 4 })
  const sockets = []
  try {
    for (let i = 0; i < Number(senders); i++) {
      sockets.push(await Bun.udpSocket({ hostname: "0.0.0.0", port: 0 }))
    }
    console.log(service, "UDP ports", sockets.map(s => s.port))
    for (const operation of phases) {
      const report = create(Report, {
        service, payload: { case: "timing", value: { operation, durationUs: 1000 } }
      })
      const payload = toBinary(Report, report)
      const rounds = operation === "transition" ? 300 : 20
      console.log(operation === "transition" ? "Drain one collector now (30 seconds)" : operation)
      for (let n = 0; n < rounds; n++) {
        for (const socket of sockets) {
          if (!socket.send(payload, port, address)) throw new Error("Local UDP send failed")
        }
        await Bun.sleep(100)
      }
      phasesSent.set(operation, rounds * sockets.length)
    }
  } finally {
    for (const socket of sockets) socket.close()
  }
}

// Optional independent read lets operators verify which collectors handled the flow.
async function countsByCollector(cutoff) {
  if (!Bun.env.VM_QUERY_URL) return null
  const response = await fetch(Bun.env.VM_QUERY_URL, {
    method: "POST",
    body: new URLSearchParams({
      query: `sum by(run,key)(sum_over_time(telemetry_bin{svc="${service}"}[5m]))`,
      time: String(cutoff)
    }),
    signal: AbortSignal.timeout(15000)
  })
  if (!response.ok) throw new Error("Metrics query failed: " + response.status)
  const summary = await response.json()
  if (summary.isPartial) throw new Error("Incomplete storage results")
  const totals = new Map()
  const before = new Set()
  const after = new Set()
  for (const { metric, value } of summary.data.result) {
    const count = Number(value[1])
    console.log(metric.run, metric.key, count)
    if (metric.key === "before") before.add(metric.run)
    if (metric.key === "after") after.add(metric.run)
    totals.set(metric.key, (totals.get(metric.key) ?? 0) + count)
  }
  if (mode === "drain" && !Array.from(before).some(run => !after.has(run))) {
    throw new Error("No receiving collector left the flow. Drain one that handled the initial packets.")
  }
  return totals
}

async function check(result) {
  const counts = await countsByCollector(result.cutoffUnix)
  if (mode === "drain" && !counts) {
    console.warn("No VM_QUERY_URL. Verify the collector change separately using service", service)
  }
  let passed = true
  for (const seconds of windows) {
    const window = result.windows.find(w => w.seconds === seconds)
    if (!window) throw new Error("Missing " + seconds + "s window")
    for (const [operation, sent] of phasesSent) {
      const rows = window.timings.filter(t => t.service === service && t.operation === operation)
      const accepted = Number(rows[0]?.count ?? "0")
      const p99 = rows[0]?.p99Us
      console.log({ seconds, operation, sent, accepted, difference: sent - accepted, p99, incomplete: window.incomplete })
      if (rows.length > 1 || !Number.isSafeInteger(accepted) || accepted < 0 || accepted > sent) passed = false
      if (accepted > 0 && Math.abs(p99 - 1000) > 50) passed = false
      if (operation !== "transition" && !accepted) passed = false
      if (counts && accepted !== (counts.get(operation) ?? 0)) passed = false
    }
  }
  if (!passed) throw new Error("Unexpected count, latency or missing traffic before/after the transition")
}

// /ready can succeed before a cold collector has its first snapshot.
const startup = Date.now()
while (true) {
  try {
    if (!(await snapshot()).stale) break
  } catch (error) {
    if (Date.now() - startup > 30000) throw error
  }
  if (Date.now() - startup > 30000) throw new Error("Dashboard still stale after 30 seconds")
  await Bun.sleep(1000)
}
await publish()
const end = Math.floor(Date.now() / 1000)
// Allow another closed interval for the final summary to reach every storage shard.
console.log("Waiting for a dashboard cutoff one interval past the last send")
while (true) {
  await Bun.sleep(3000)
  const result = await snapshot()
  if (!result.stale && result.cutoffUnix > end + 10) {
    await check(result)
    break
  }
  if (Date.now() / 1000 > end + 120) throw new Error("No fresh dashboard snapshot within two minutes")
}
