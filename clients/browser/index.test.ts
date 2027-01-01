import { afterEach, expect, test } from "bun:test"
import { Telemetry } from "./index.ts"

const originalFetch = globalThis.fetch
afterEach(() => { globalThis.fetch = originalFetch })

test("sends one header to the application relay without disclosing the page URL", () => {
    const reports: string[] = []
    const requests: RequestInit[] = []
    globalThis.fetch = (async (url, init) => {
        if (url !== relay || !init) throw new Error("Wrong relay")
        requests.push(init)
        reports.push(new Headers(init.headers).get("X-Telemetry-Report")!)
        return new Response(null, { status: 204 })
    }) as typeof fetch

    const relay = "https://example.org/metrics"
    const client = new Telemetry(relay)
    client.timing("pay", -1)
    client.timing("pay", Number.NaN)
    client.timing("pay", Infinity)
    client.timing("pay?customer=1", 10)
    client.failure("x".repeat(97), "Error")
    client.failure("pay", "error detail")
    client.timing("pay", 0)
    client.timing("pay", 1.2349)
    client.timing("pay", 5_000_000)
    client.failure("pay", "TypeError")
    expect(reports).toEqual(["timing pay 0", "timing pay 1234", "timing pay 4294967295", "failure pay TypeError"])
    for (const request of requests) {
        expect(request.method).toBe("POST")
        expect(request.mode).toBe("same-origin")
        expect(request.redirect).toBe("error")
        expect(request.referrerPolicy).toBe("no-referrer")
        expect(request.body).toBeUndefined()
    }
})

test("reports only unsigned integer gauges, including zero", () => {
    const reports: string[] = []
    globalThis.fetch = (async (_, init) => {
        reports.push(new Headers(init?.headers).get("X-Telemetry-Report")!)
        return new Response(null, { status: 204 })
    }) as typeof fetch
    const client = new Telemetry("/metrics")
    client.gauge("bad label", 1)
    for (const value of [-1, 0.5, NaN, Infinity, 2 ** 32, 0, 0xffff_ffff]) client.gauge("active", value)
    expect(reports).toEqual(["gauge active 0", "gauge active 4294967295"])
})

test("drops excess requests and recovers from a failed relay without retries", async () => {
    const pending = Promise.withResolvers<Response>()
    let count = 0
    globalThis.fetch = (() => {
        count++
        return pending.promise
    }) as typeof fetch
    const client = new Telemetry("/metrics")
    for (let i = 0; i < 100; i++) client.timing("pay", 10)
    expect(count).toBe(4)
    pending.reject(new Error("offline"))
    await Promise.resolve()
    client.failure("pay", "Timeout")
    expect(count).toBe(5)
})
