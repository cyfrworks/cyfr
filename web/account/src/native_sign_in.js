// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// `cyfr-native-sign-in/v3` as the account pages speak it, held to
// contracts/vectors/native_sign_in.json: the request the CYFR app opens
// /account/app with, what a passkey signs for it, and the links that bring its
// person back. The app is `prism-host` (apps/prism/host/src/signin.rs).

import {binary, check, fields, invalid, isMs, isObject, jcs, refuse, sha256, utf8} from "./encoding.js"
import {fragment} from "./sign_in.js"
// The contract itself, of which the build takes the limits and the scheme along (build.mjs).
import CONTRACT from "../../../contracts/vectors/native_sign_in.json" with {type: "json"}

const PROTOCOL = "cyfr-native-sign-in/v3"
const VERSION = 3
const FIELDS = ["v", "attempt", "expires_at"]

/** The longest from now that a request may end: as long as an attempt lives, and room for clocks that differ. */
const LONGEST_MS = CONTRACT.limits.attempt_ms + CONTRACT.limits.clock_ms

/** Refuses (`ends_too_late`) a request of the app's that ends at `expiresAt`, later than any it opens a page with does: a link that is to lie about until somebody follows it. */
export function endsInTime(expiresAt, now) {
  if (!(expiresAt - now <= LONGEST_MS)) refuse("ends_too_late")
}

/**
 * Read a request from its JSON map as it is at `now`: `{attempt, expiresAt}`, the
 * app's own number and when it takes no answer any more. One that ends later than
 * any the app makes does is refused (`endsInTime`).
 */
export function readRequest(map, now) {
  if (!isObject(map)) invalid("request")
  fields(map, FIELDS)
  check(map, "v", (v) => v === VERSION)
  binary(map, "attempt", CONTRACT.limits.attempt_bytes)
  check(map, "expires_at", isMs)
  endsInTime(map.expires_at, now)
  return {attempt: map.attempt, expiresAt: map.expires_at}
}

/** The 32 bytes a passkey signs to say who is there, for this request alone. */
export const asked = ({attempt}) => sha256(utf8(jcs({protocol: PROTOCOL, attempt})))

/** A link back to the app, whose own name is its scheme: to one of the places it reads under `account`. */
const back = (place) => `${CONTRACT.scheme}:/account/${place}`

/** The link back to the app with the passkey's `answer` over `asked`, whose challenge is the attempt. */
export const doneLink = (answer) => back(`done?answer=${fragment(answer)}`)

/** The link back to the app with the passkey's `answer` to a CYFR that asks whether a computer is let in. */
export const letInLink = (answer) => back(`let-in?answer=${fragment(answer)}`)

/** The link back to the app for a person who went back without signing. */
export const noneLink = ({attempt}) => back(`none?attempt=${attempt}`)
