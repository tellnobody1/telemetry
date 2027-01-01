"use strict"

import { isIP } from "node:net"

export const addressFamily = isIP
export const environment = key => () => Bun.env[key]
export const uuid = () => crypto.randomUUID()
export const udpSocket = options => () => Bun.udpSocket(options)
export const close = socket => () => socket.close()
export const onSignal = name => stop => () => {
  process.on(name, stop)
}
