"use strict"

// Use the same Spago revisions for code generation and the runtime.
const { packages } = await Bun.file("spago.lock").json()
const codegen = name => import(`../.spago/p/${name}/${packages[name].rev}/codegen/index.mjs`)
const { readSchema, generate } = await codegen("protobuf")
const { connect } = await codegen("connectrpc")
const { schema } = readSchema(".build/telemetry.pb", "telemetry.proto")
await Bun.write("src/Wire.purs", generate(schema, { moduleName: "Wire", service: connect }))
