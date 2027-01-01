"use strict"

// Use the same Spago revisions for code generation and the runtime.
const { packages } = await Bun.file("spago.lock").json()
const codegen = name => import(`../.spago/p/${name}/${packages[name].rev}/codegen/index.mjs`)
const { readSchema, generate } = await codegen("protobuf")
const { connect } = await codegen("connectrpc")
const { schema } = readSchema(".build/telemetry.pb", "telemetry.proto")
const source = generate(schema, { moduleName: "Wire", service: connect })
await Bun.write("proto/src/Wire.purs", source)

// The old dashboard generated its own Wire module. The schema may have
// changed since that build, so the two generated files can differ.
const previous = Bun.file("web/src/Wire.purs")
if (await previous.exists() && (await previous.text()).startsWith("-- Generated from telemetry.proto.\nmodule Wire where\n")) {
  await previous.delete()
}
