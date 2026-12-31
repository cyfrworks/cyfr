// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// `cyfr-native-sign-in/v1` as the account pages speak it, held to
// contracts/vectors/native_sign_in.json: the request the CYFR app opens
// /account/device with, and the two links that bring its person back. The app
// is `prism-host` (apps/prism/host/src/signin.rs).

import {binary, check, fields, invalid, isDigest, isObject, utf8} from "./encoding.js"
import {keyOf} from "./identity.js"
import {isText} from "./sign_in.js"

const VERSION = 1
const ATTEMPT_BYTES = 32
const KEY_BYTES = 32
const MAX_NAME_BYTES = 64
const HOLDERS = ["chip", "software"]
const FIELDS = ["v", "attempt", "key", "kid", "code", "name", "holder_kind"]

/** A key's short code, by which people compare it: the first 16 hex digits of its kid. */
export const shortCode = (kid) => kid.slice("sha256:".length, "sha256:".length + 16)

/** A short code as the app shows it too: in groups of four. */
export const grouped = (code) => code.match(/.{4}/g).join(" ")

/**
 * Read a request from its JSON map: `{attempt, name, device, known}`, with
 * `device` the offered key as a log lists it and `known` the kid of the key
 * the app already holds, if it names one. The kid and the code are worked out
 * from the key, and a request that says others is refused.
 */
export async function readRequest(map) {
  if (!isObject(map)) invalid("request")
  fields(map, FIELDS, ["known"])
  check(map, "v", (v) => v === VERSION)
  binary(map, "attempt", ATTEMPT_BYTES)
  const device = await keyOf({pub: binary(map, "key", KEY_BYTES)})
  check(map, "kid", (kid) => kid === device.kid)
  check(map, "code", (code) => code === shortCode(device.kid))
  check(map, "name", (name) => isText(name) && utf8(name).length <= MAX_NAME_BYTES)
  check(map, "holder_kind", (kind) => HOLDERS.includes(kind))
  if (Object.hasOwn(map, "known")) check(map, "known", isDigest)
  return {attempt: map.attempt, name: map.name, device, known: map.known}
}

/** The link back to the app once `account` lists its key `kid`. It proves nothing: the app reads the account's log. */
export const doneLink = ({attempt}, {account, kid}) => `run.cyfr.app:/account/done?attempt=${attempt}&account=${account}&kid=${kid}`

/** The link back to the app for a person who went back without signing in. */
export const noneLink = ({attempt}) => `run.cyfr.app:/account/none?attempt=${attempt}`
