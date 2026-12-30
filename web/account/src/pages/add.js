// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/add#key=&alg=&kind=&code=: a device added to the account of
// the passkey the person picks (plan §7). The device shows its short code;
// the page shows the same code from the key in the link and refuses a
// link whose code is not its key's. A first assertion names the account,
// the page reads its log and composes `add_key`, and a second assertion,
// restricted to that passkey, signs it. A lost response resends the same
// entry; `exists` is success. The device learns of it by reading its
// account's log.
//
// In the CYFR app's own window, with `app=1`, it is the app's sign-in
// (app_sign_in.js): the passkey is asked for as the page opens, with no
// press, and proves the account; the app's key is added unless the account
// lists a key this computer holds. There is no code to compare: the app
// drew the key and opened the page itself.

import {APP_TITLE, listedOf, noneFragment, readAppSignIn} from "../app_sign_in.js"
import {refuse, unb64} from "../encoding.js"
import {keyOf} from "../identity.js"
import {deviceAdded, endAppSignIn, here, namedByPasskey, shortCode} from "./common.js"
import {$, attempt, only, refusedPasskey, say, words} from "../view.js"

/** The device key a link names, its kid's short code matching the link's `code`; throws `bad_link`. */
export async function readDevice(params) {
  const pub = unb64(params.get("key"), 32)
  if (!pub || params.get("alg") !== "ed25519" || params.get("kind") !== "device") refuse("bad_link")
  const key = await keyOf({pub})
  if (shortCode(key.kid) !== params.get("code")) refuse("bad_link")
  return key
}

/**
 * The adding, step by step: `sign()` names the account and signs the
 * entry (two ceremonies), `send()` appends it and may be sent again after
 * a lost response. `sign()` resolves to "listed" when the account already
 * lists the device.
 */
export function adding(env, place, device) {
  let session = null
  let signed = null
  return {
    async sign() {
      session = await namedByPasskey(env, place.directory)
      if (session.state.keys.some((key) => key.kid === device.kid)) return "listed"
      signed = await deviceAdded(env, session, device)
      return "signed"
    },
    send: () => place.directory.append(session.identifier, signed)
  }
}

/**
 * The app's sign-in with a passkey: the account it proves, and the kid of
 * the key this computer then holds on it. Once `going()` is false it asks
 * for nothing more, adds nothing and answers null.
 */
export async function signInWithPasskey(env, place, {known}, device, going) {
  const session = await namedByPasskey(env, place.directory)
  const {identifier, state} = session
  const listed = listedOf(state, [device.kid, ...known])
  if (listed) return {identifier, kid: listed}
  if (!going()) return null
  const entry = await deviceAdded(env, session, device)
  if (!going()) return null
  await place.directory.append(identifier, entry)
  return {identifier, kid: device.kid}
}

// The refusals that mean the passkey used is none the account takes.
const NOT_TAKEN = new Set(["no_account", "unknown_passkey", "not_proven"])

/**
 * The app's sign-in, asked for at once (`ask`). It ends at none for a refused
 * passkey, one the account does not take, or Back; any other failure, the
 * account service's own before anything is asked among them, is said, and
 * Back ends it. The app takes the first ending alone, so nothing after it, a
 * Back or a ceremony that settles late, changes anything.
 */
async function runApp(doc, env, app, ask) {
  doc.title = APP_TITLE
  only(doc, "app")
  let ended = false
  const end = (then) => {
    if (ended) return
    ended = true
    then()
  }
  const none = () => end(() => env.readdress(`#${noneFragment(app)}`))
  $(doc, "app-back").addEventListener("click", (event) => {
    event.preventDefault()
    none()
  })
  try {
    const answer = await ask(() => !ended)
    end(() => endAppSignIn(doc, env, app, answer))
  } catch (error) {
    if (refusedPasskey(error) || NOT_TAKEN.has(error?.reason)) none()
    else if (!ended) say(doc, "app-error", words(error))
  }
}

export async function run(doc, env) {
  let device
  let place
  let app
  try {
    const params = new URLSearchParams(env.location.hash.slice(1))
    device = await readDevice(params)
    app = readAppSignIn(params, env.userAgent)
    place = await here(env)
  } catch (error) {
    if (app) return runApp(doc, env, app, () => Promise.reject(error))
    say(doc, "refused-text", words(error))
    only(doc, "refused")
    return
  }
  if (app) return runApp(doc, env, app, (going) => signInWithPasskey(env, place, app, device, going))
  $(doc, "device-code").textContent = shortCode(device.kid)
  only(doc, "ask")

  const flow = adding(env, place, device)
  const send = async () => {
    await flow.send()
    only(doc, "added")
  }
  const button = $(doc, "add")
  const retry = $(doc, "retry")
  button.addEventListener("click", async () => {
    let signed = null
    await attempt(doc, button, "ask-error", async () => (signed = await flow.sign()))
    if (signed === "listed") only(doc, "added")
    if (signed !== "signed") return
    only(doc, "sending")
    await attempt(doc, retry, "sending-error", send)
  })
  retry.addEventListener("click", () => attempt(doc, retry, "sending-error", send))
}
