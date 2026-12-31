// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// `cyfr-native-sign-in/v1` as the account pages speak it, held to
// contracts/vectors/native_sign_in.json: the request the CYFR app opens
// /account/device with, and the two links that bring its person back. The app
// is `prism-host` (apps/prism/host/src/signin.rs).

import {binary, check, fields, invalid, isDigest, isIdentifier, isMs, isObject, refuse, utf8} from "./encoding.js"
import {keyOf} from "./identity.js"
// The contract itself, of which the build takes the limits along (build.mjs).
import CONTRACT from "../../../contracts/vectors/native_sign_in.json" with {type: "json"}

const VERSION = 1
const ATTEMPT_BYTES = 32
const KEY_BYTES = 32
const MAX_NAME_BYTES = 64
const HOLDERS = ["chip", "software"]
const FIELDS = ["v", "attempt", "key", "kid", "code", "name", "holder_kind", "expires_at"]

/** A key's short code, by which people compare it: the first 16 hex digits of its kid. */
export const shortCode = (kid) => kid.slice("sha256:".length, "sha256:".length + 16)

/** A short code as the app shows it too: in groups of four. */
export const grouped = (code) => code.match(/.{4}/g).join(" ")

/**
 * Whether a device may call itself `name`: whoever is shown it sees what it
 * says. It is of no control character and none of Unicode's bidirectional
 * controls, as Prima has it (`is_name`, crates/prima/src/device/wire.rs).
 */
const isName = (name) => typeof name === "string" && name !== "" && utf8(name).length <= MAX_NAME_BYTES && !/[\p{Cc}\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/u.test(name)

/** The longest from now that a request may end: as long as an attempt lives, and room for clocks that differ. */
const LONGEST_MS = CONTRACT.limits.attempt_ms + CONTRACT.limits.clock_ms

/**
 * Read a request from its JSON map as it is at `now`: `{attempt, name, device, expiresAt,
 * account, known}`, with `device` the offered key as a log lists it,
 * `expiresAt` when the app takes no answer any more, and, of an app that has
 * them, `account` its account and `known` the kid of the key it already holds.
 * The kid and the code are worked out from the key, and a request that says
 * others is refused. So is one that ends later than any the app makes does
 * (`ends_too_late`): a link that is to lie about until somebody follows it.
 */
export async function readRequest(map, now) {
  if (!isObject(map)) invalid("request")
  fields(map, FIELDS, ["account", "known"])
  check(map, "v", (v) => v === VERSION)
  binary(map, "attempt", ATTEMPT_BYTES)
  const device = await keyOf({pub: binary(map, "key", KEY_BYTES)})
  check(map, "kid", (kid) => kid === device.kid)
  check(map, "code", (code) => code === shortCode(device.kid))
  check(map, "name", isName)
  check(map, "holder_kind", (kind) => HOLDERS.includes(kind))
  check(map, "expires_at", isMs)
  if (Object.hasOwn(map, "account")) check(map, "account", isIdentifier)
  if (Object.hasOwn(map, "known")) check(map, "known", isDigest)
  if (!(map.expires_at - now <= LONGEST_MS)) refuse("ends_too_late")
  return {attempt: map.attempt, name: map.name, device, expiresAt: map.expires_at, account: map.account, known: map.known}
}

/** The link back to the app once `account` lists its key `kid`. It proves nothing: the app reads the account's log. */
export const doneLink = ({attempt}, {account, kid}) => `run.cyfr.app:/account/done?attempt=${attempt}&account=${account}&kid=${kid}`

/** The link back to the app for a person who went back without signing in. */
export const noneLink = ({attempt}) => `run.cyfr.app:/account/none?attempt=${attempt}`
