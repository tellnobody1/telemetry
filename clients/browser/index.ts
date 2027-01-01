const label = /^[A-Za-z0-9./:_-]{1,96}$/

/** Best-effort reports to an application-owned, same-origin HTTP relay. */
export class Telemetry {
    private readonly endpoint: string
    private pending = 0

    constructor(endpoint: string) {
        this.endpoint = endpoint
    }

    /** Pass elapsed milliseconds, e.g. the difference between performance.now() readings. */
    timing(operation: string, elapsedMs: number): void {
        if (!label.test(operation) || !Number.isFinite(elapsedMs) || elapsedMs < 0) return
        const micros = Math.min(0xffff_ffff, Math.trunc(elapsedMs * 1000))
        void this.send(`timing ${operation} ${micros}`)
    }

    /** Report the current value of an unsigned 32-bit gauge, including zero. */
    gauge(name: string, value: number): void {
        if (!label.test(name) || !Number.isInteger(value) || value < 0 || value > 0xffff_ffff) return
        void this.send(`gauge ${name} ${value}`)
    }

    /** Supply fixed labels only. Never pass exception text or stack traces. */
    failure(group: string, type: string): void {
        if (!label.test(group) || !label.test(type)) return
        void this.send(`failure ${group} ${type}`)
    }

    private async send(report: string): Promise<void> {
        if (this.pending >= 4) return
        this.pending++
        try {
            await fetch(this.endpoint, {
                method: "POST",
                mode: "same-origin",
                redirect: "error",
                referrerPolicy: "no-referrer",
                headers: { "X-Telemetry-Report": report },
                signal: AbortSignal.timeout(5000),
            })
        } catch {
            // Never turn a failed report into a new error for the application.
        } finally {
            this.pending--
        }
    }
}
