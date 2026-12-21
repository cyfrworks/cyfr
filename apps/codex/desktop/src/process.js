// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The private messages between this main process and the cyfr it starts
// (tests/fixtures/desktop-process.json): one JSON object a line, each with
// version 2, its type and exactly its type's fields: text, but for attempt,
// the proposal's number, id, a departure's or the passkey page's opening's,
// and offer, an update's question's, whole ones from 1; update-pressed's
// step one of an update's (policy.js UPDATE_STEPS); forget's and name's home an
// origin in its one spelling, and name's name a person's name for a CYFR.

import {UPDATE_STEPS, isName} from "./policy.js"

export const VERSION = 2

export const MAX_LINE = 64 * 1024

// The header of the chooser's requests that carries the run token, which
// main adds to those of the chooser's own top document alone (app.js
// runHeader) and cyfr reads nowhere else (internal/desktop RunHeader).
export const RUN_HEADER = "Cyfr-Run"

const FIELDS = {
  ready: {required: ["url"], optional: ["rail", "update"]},
  "signed-in": {required: ["rail"]},
  "signed-out": {required: []},
  listed: {required: []},
  unlisted: {required: []},
  "not-signed-in": {required: []},
  account: {required: ["id", "url"]},
  home: {required: ["home", "attempt"], optional: ["proxy"]},
  opened: {required: ["home", "attempt"], optional: ["url"]},
  locked: {required: [], optional: ["home"]},
  ending: {required: []},
  left: {required: ["id"]},
  store: {required: [], optional: ["key"]},
  "home-ready": {required: ["home", "attempt"]},
  lock: {required: []},
  leave: {required: ["id"]},
  shutdown: {required: []},
  forget: {required: ["home"]},
  name: {required: ["home", "name"]},
  "sign-out": {required: []},
  "account-done": {required: ["id", "fragment"]},
  "account-failed": {required: ["id"]},
  "update-shown": {required: []},
  "update-hidden": {required: []},
  "update-pressed": {required: ["step"]},
  update: {required: ["offer"]},
  "update-closed": {required: []}
}

const FROM_CYFR = ["ready", "signed-in", "signed-out", "not-signed-in", "listed", "unlisted", "account", "home", "opened", "locked", "ending", "left",
  "update-shown", "update-hidden"]
const FROM_MAIN = ["store", "home-ready", "lock", "leave", "shutdown", "forget", "name", "sign-out", "account-done",
  "account-failed", "update-pressed", "update", "update-closed"]

export class Refused extends Error {
  constructor(reason) {
    super(`not a message from cyfr: ${reason}`)
    this.reason = reason
  }
}

const isObject = (v) => v !== null && typeof v === "object" && !Array.isArray(v)

/** Whether `v` is an origin in its one spelling, as URL writes it. */
export function isOrigin(v) {
  if (typeof v !== "string") return false
  try {
    return new URL(v).origin === v
  } catch {
    return false
  }
}

// The fields that are a number, a whole one from 1.
const whole = (key) => key === "attempt" || key === "id" || key === "offer"

/**
 * Whether `v` is a SOCKS5 proxy on 127.0.0.1 at a port, in its one
 * spelling: socks5://127.0.0.1:<1 to 65535, no leading zero>.
 */
export function loopbackProxy(v) {
  const m = /^socks5:\/\/127\.0\.0\.1:([1-9][0-9]{0,4})$/.exec(v)
  return !!m && Number(m[1]) <= 65535
}

/** Read one line cyfr sent, or throw `Refused` with its reason. */
export function readFromCyfr(line) {
  if (typeof line !== "string" || line.length > MAX_LINE) throw new Refused("size")
  let m
  try {
    m = JSON.parse(line)
  } catch {
    throw new Refused("shape")
  }
  if (!isObject(m)) throw new Refused("shape")
  if (!Object.hasOwn(m, "version") || m.version !== VERSION) throw new Refused("version")
  if (!FROM_CYFR.includes(m.type)) throw new Refused("type")
  const {required, optional = []} = FIELDS[m.type]
  for (const key of Object.keys(m)) {
    if (!["version", "type", ...required, ...optional].includes(key)) throw new Refused("fields")
  }
  for (const key of [...required, ...optional.filter((k) => Object.hasOwn(m, k))]) {
    const valid = whole(key) ? Number.isSafeInteger(m[key]) && m[key] > 0 : typeof m[key] === "string" && m[key] !== ""
    if (!valid) throw new Refused("fields")
  }
  // The engine's route to a CYFR reached by its link is a SOCKS5 proxy on
  // 127.0.0.1 alone.
  if (Object.hasOwn(m, "proxy") && !loopbackProxy(m.proxy)) throw new Refused("fields")
  return m
}

/** One line of a message main sends cyfr. */
export function toCyfr(type, fields = {}) {
  if (!FROM_MAIN.includes(type)) throw new Error(`main does not send ${type}`)
  const {required, optional = []} = FIELDS[type]
  const m = {version: VERSION, type}
  for (const key of [...required, ...optional.filter((k) => fields[k])]) {
    if (!Object.hasOwn(fields, key)) throw new Error(`${type} needs ${key}`)
    if (whole(key) && !(Number.isSafeInteger(fields[key]) && fields[key] > 0)) throw new Error(`${type} needs ${key} as a whole number from 1`)
    if (["forget", "name"].includes(type) && key === "home" && !isOrigin(fields.home)) throw new Error(`${type} needs home as an origin`)
    if (key === "name" && !isName(fields.name)) throw new Error("name needs a name for a CYFR")
    if (key === "step" && !UPDATE_STEPS.includes(fields.step)) throw new Error(`${type} needs one of an update's steps`)
    m[key] = fields[key]
  }
  return JSON.stringify(m) + "\n"
}

/**
 * Lines as they arrive on a stream: `feed` takes each chunk and calls
 * `line` for every whole line; a line past MAX_LINE is refused.
 */
export function lines(line) {
  let held = ""
  return (chunk) => {
    held += chunk
    let at
    while ((at = held.indexOf("\n")) >= 0) {
      const one = held.slice(0, at)
      held = held.slice(at + 1)
      line(one)
    }
    if (held.length > MAX_LINE) throw new Refused("size")
  }
}

