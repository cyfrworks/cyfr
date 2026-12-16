// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The CYFR app's sign-in on the account pages, held to
// tests/fixtures/app_sign_in.json: what /account/add and /account/recover
// read when the app opens them in its account window, and the address they
// end at, which the app reads. The app's window says it is the app's by its
// user agent: in any browser `app=1` means nothing, so a link sent to
// someone never adds a stranger's key under the app's words.

import {isDigest, refuse, unb64} from "./encoding.js"

const APP = "CYFR-App/1"

/** What each page says it does in the app's account window. */
export const APP_TITLE = "Sign in to the CYFR app"

/**
 * The app's sign-in the page's parameters ask for, `{attempt, known}`:
 * the app's name for this opening, and the kids of the keys it holds
 * open. Null outside the app's account window or without `app=1`; throws
 * `bad_link` for one that does not read.
 */
export function readAppSignIn(params, userAgent) {
  if (params.get("app") !== "1" || !userAgent.split(" ").includes(APP)) return null
  const attempt = params.get("attempt")
  const named = params.get("known")
  const known = named ? named.split(",") : []
  if (!unb64(attempt, 32) || named === null || !known.every(isDigest)) refuse("bad_link")
  return {attempt, known}
}

/** The first of `kids` the account's `state` lists as a device's, or undefined. */
export const listedOf = (state, kids) => kids.find((kid) => state.keys.some((key) => key.kind === "device" && key.kid === kid))

/** The fragment the page ends at: the account signed in, the kid of its key this computer holds, and the attempt answered. */
export const doneFragment = ({attempt}, {identifier, kid}) => `done=${identifier}&kid=${kid}&attempt=${attempt}`
