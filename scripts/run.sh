#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
exec bun "$PWD/.build/collector.mjs"
