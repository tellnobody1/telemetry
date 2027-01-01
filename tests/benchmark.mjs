"use strict"

const web = import.meta.dir + "/../web"
const proto = name => import(Bun.resolveSync("@bufbuild/protobuf" + name, web))
const { create, createFileRegistry, fromBinary, toBinary } = await proto("")
const { FileDescriptorSetSchema } = await proto("/wkt")
const schema = createFileRegistry(fromBinary(FileDescriptorSetSchema, await Bun.file(web + "/.build/telemetry.pb").bytes()))
const Report = schema.getMessage("telemetry.v1.Report")
const Snapshot = schema.getMessage("telemetry.v1.Snapshot")
const pid = Bun.argv[2]
const command = (...cmd) => {
  const p = Bun.spawnSync(cmd)
  if (!p.success) throw new Error("Failed to sample " + cmd.join(" "))
  return p.stdout.toString().trim()
}
const disk = store => parseInt(command("du", "-sk", ".build/stores/data/" + store))
const ticks = process.platform === "linux" ? Number(command("getconf", "CLK_TCK")) : 0
async function usage() {
  const [time, rss] = command("ps", "-p", pid, "-o", "time=,rss=").split(/\s+/)
  let cpu = time.split("-").at(-1).split(":").reduce((sum, v) => sum * 60 + Number(v), 0)
  if (ticks) {
    const fields = (await Bun.file("/proc/" + pid + "/stat").text()).split(" ")
    cpu = (Number(fields[13]) + Number(fields[14])) / ticks
  }
  return { cpu, rss: Number(rss) }
}
async function read(port, path, headers, body) {
  const response = await fetch("http://127.0.0.1:" + port + path, {
    method: "POST", headers, body, redirect: "error", signal: AbortSignal.timeout(5000)
  })
  if (!response.ok) throw new Error(path + " returned " + response.status)
  return response
}
async function snapshot() {
  const response = await read(8080, "/telemetry.v1.Dashboard/GetSnapshot",
    { "Content-Type": "application/proto", "Connect-Protocol-Version": "1" }, new Uint8Array())
  return fromBinary(Snapshot, new Uint8Array(await response.arrayBuffer()))
}
async function queryTimings(prefix, time, uncached) {
  const query = `sum(sum_over_time(telemetry_bin{svc=~"${prefix}.*"}[24h]))`
  const start = performance.now()
  const response = await read(8428, "/api/v1/query", {}, new URLSearchParams({ query, time, nocache: uncached ? "1" : "0" }))
  const result = await response.json()
  if (result.isPartial || result.status !== "success") throw new Error("Incomplete metric results")
  return { count: Number(result.data.result[0]?.value[1] ?? 0), ms: (performance.now() - start).toFixed(2) }
}
async function queryErrors(prefix, cutoff) {
  const query = `source:="telemetry.errors.v1" svc:="${prefix}"* | uniq by (svc,key,run,_time,n) | stats sum(n) as total, count() as rows`
  const params = new URLSearchParams({ query, start: cutoff - 31 * 86400, end: cutoff })
  const start = performance.now()
  const response = await read(9428, "/select/logsql/query", {}, params)
  if (response.headers.get("vl-partial-response") === "true") throw new Error("Incomplete log results")
  const { rows, total } = await response.json()
  return { count: rows === "0" ? 0 : Number(total), ms: (performance.now() - start).toFixed(2) }
}

async function run(socket, rate, services, operations, groups) {
  const prefix = "bench-" + Date.now() + "-"
  const packets = []
  for (let i = 0; i < Math.max(services, operations, groups); i++) {
    const service = prefix + i % services
    const timing = { case: "timing", value: { operation: "op" + i % operations, durationUs: 1000 } }
    const error = { case: "failure", value: { groupId: "g" + i % groups, exceptionType: "Test", exceptionMessage: "synthetic" } }
    for (const payload of [timing, error]) packets.push(toBinary(Report, create(Report, { service, payload })))
  }
  const beforeVM = disk("metrics")
  const beforeVL = disk("logs")
  const initial = await usage()
  const start = performance.now()
  let sent = 0
  // Two seconds at 100 ticks/s. Never accumulate a backlog of send tokens.
  for (let tick = 0; tick < 200; tick++) {
    for (let n = 0; n < rate / 100; n++) {
      if (!socket.send(packets[sent % packets.length], 8125, "127.0.0.1")) throw new Error("UDP send failed")
      sent++
    }
    await Bun.sleep(10)
  }
  const elapsed = performance.now() - start
  const end = Date.now()
  const last = await usage()
  const cpu = ((last.cpu - initial.cpu) * 100000 / elapsed).toFixed(1)
  let cutoff = 0
  while (Date.now() - end < 45000) {
    await Bun.sleep(250)
    const result = await snapshot()
    if (result.stale || result.errorsIncomplete || result.cutoffUnix * 1000 <= end || result.cutoffUnix === cutoff) continue
    cutoff = result.cutoffUnix
    const lag = Date.now() - end
    const window = result.windows.find(w => w.seconds === 86400)
    const observed = rows => rows.filter(r => r.service.startsWith(prefix))
      .reduce((n, r) => n + Number(r.count), 0)
    const timings = observed(window.timings)
    const errors = observed(result.errors)
    const first = await queryTimings(prefix, cutoff, true)
    await queryTimings(prefix, cutoff, false)
    const repeat = await queryTimings(prefix, cutoff, false)
    const logs = await queryErrors(prefix, cutoff)
    if (timings !== first.count || timings !== repeat.count || errors !== logs.count) {
      console.warn("Visibility lag", { prefix, cutoff, timings, errors, first, repeat, logs })
      continue
    }
    const vm = disk("metrics")
    const vl = disk("logs")
    console.log(rate, Math.round(sent * 1000 / elapsed), services, operations, groups, sent, timings, errors,
      sent - timings - errors, cpu, last.rss, vm, vm - beforeVM, vl, vl - beforeVL, first.ms, repeat.ms, logs.ms, lag)
    return
  }
  throw new Error("No consistent fresh snapshot within 45 seconds")
}

await snapshot()
const socket = await Bun.udpSocket({ hostname: "127.0.0.1", port: 0 })
try {
  console.log("target/s actual/s services ops groups sent timings errors gap cpu% rssKiB vmKiB vmDeltaKiB vlKiB vlDeltaKiB vmUncachedMs vmRepeatMs vlMs lagMs")
  for (const test of [[100,1,1,1], [500,1,1,1], [100,8,1,1], [100,1,16,1], [100,1,1,16]]) await run(socket, ...test)
} finally {
  socket.close()
}
