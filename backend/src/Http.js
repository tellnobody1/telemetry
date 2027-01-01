"use strict"

export const serve = options => () => Bun.serve(options)
export const stop = server => () => server.stop(true)
export const method = request => () => request.method
export const path = request => () => new URL(request.url).pathname
export const body = request => () => request.bytes()
export const response = bytes => options => () => new Response(bytes, options)
export const file = name => () => Bun.file(name).bytes()
export const monotonic = () => performance.now()

export const streaming = source => options => () =>
  new Response(new ReadableStream(source, { highWaterMark: 0 }), options)
export const enqueue = controller => bytes => () => controller.enqueue(bytes)
export const close = controller => () => controller.close()
