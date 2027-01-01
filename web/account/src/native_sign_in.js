// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// `cyfr-native-sign-in/v2` as the account pages speak it, held to
// contracts/vectors/native_sign_in.json: the request the CYFR app opens
// /account/device with, what a passkey signs to say that it was used for it,
// and the two links that bring its person back. The app is `prism-host`
// (apps/prism/host/src/signin.rs).

import {binary, check, fields, invalid, isDigest, isIdentifier, isMs, isObject, jcs, refuse, sha256, utf8} from "./encoding.js"
import {keyOf} from "./identity.js"
import {fragment} from "./sign_in.js"
// The contract itself, of which the build takes the limits and the scheme along (build.mjs).
import CONTRACT from "../../../contracts/vectors/native_sign_in.json" with {type: "json"}

const PROTOCOL = "cyfr-native-sign-in/v2"
const VERSION = 2
const ATTEMPT_BYTES = 32
const KEY_BYTES = 32
const FIELDS = ["v", "attempt", "key", "expires_at"]

/** The longest from now that a request may end: as long as an attempt lives, and room for clocks that differ. */
const LONGEST_MS = CONTRACT.limits.attempt_ms + CONTRACT.limits.clock_ms

/** Refuses (`ends_too_late`) a request of the app's that ends at `expiresAt`, later than any it opens a page with does: a link that is to lie about until somebody follows it. */
export function endsInTime(expiresAt, now) {
  if (!(expiresAt - now <= LONGEST_MS)) refuse("ends_too_late")
}

/**
 * Read a request from its JSON map as it is at `now`: `{attempt, device,
 * expiresAt, account, known}`, with `device` the offered key as a log lists it,
 * `expiresAt` when the app takes no answer any more, and, of an app that has
 * them, `account` its account and `known` the kid of the key it already holds.
 * One that ends later than any the app makes does is refused
 * (`ends_too_late`): a link that is to lie about until somebody follows it.
 */
export async function readRequest(map, now) {
  if (!isObject(map)) invalid("request")
  fields(map, FIELDS, ["account", "known"])
  check(map, "v", (v) => v === VERSION)
  binary(map, "attempt", ATTEMPT_BYTES)
  const device = await keyOf({pub: binary(map, "key", KEY_BYTES)})
  check(map, "expires_at", isMs)
  if (Object.hasOwn(map, "account")) check(map, "account", isIdentifier)
  if (Object.hasOwn(map, "known")) check(map, "known", isDigest)
  endsInTime(map.expires_at, now)
  return {attempt: map.attempt, device, expiresAt: map.expires_at, account: map.account, known: map.known}
}

/** The 32 bytes a passkey signs to say that it was used for this request, and for its key alone. */
export const asked = ({attempt, device: {kid}}) => sha256(utf8(jcs({protocol: PROTOCOL, attempt, kid})))

/** A link back to the app, whose own name is its scheme: to one of the places it reads under `account`. */
export const back = (place) => `${CONTRACT.scheme}:/account/${place}`

/** The link back to the app with what a passkey signed: `{account, entry}`, the entry that lists the request's key, or `{proof}`, an answer over `asked`. */
export const doneLink = ({attempt}, signed) => back(`done?attempt=${attempt}&signed=${fragment(signed)}`)

/** The link back to the app for a person who went back without signing in. */
export const noneLink = ({attempt}) => back(`none?attempt=${attempt}`)
