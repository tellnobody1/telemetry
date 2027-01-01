"use strict"

import { RedisClient } from "bun"
import record from "../../backend/record.lua"

export const recordScript = record
export const open = url => options => () => new RedisClient(url, options)
export const close = client => () => client.close()
export const send = client => command => args => () => client.send(command, args)
