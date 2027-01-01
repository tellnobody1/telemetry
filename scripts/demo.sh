#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
exec 3>"/dev/udp/127.0.0.1/${UDP_PORT:-8125}"
send() {
  printf 'service: "demo.checkout" %s\n' "$1" | protoc --encode=telemetry.v1.Report proto/telemetry.proto >&3
}
for duration in 900 1200 2800 5400 10800 21800 67000 135000; do
  send "timing { operation: \"authorize\" duration_us: $duration }"
done
send 'gauge { name: "workers.active" value: 3 }'
for _ in 1 2 3; do
  send 'failure { group_id: "payment.timeout" exception_type: "Timeout" exception_message: "The payment gateway timed out" frames: "Gateway.authorize:84" frames: "Checkout.submit:29" }'
done
echo 'Sent eight timings, one gauge and three errors. Watch for demo.checkout on the next completed refresh.'
