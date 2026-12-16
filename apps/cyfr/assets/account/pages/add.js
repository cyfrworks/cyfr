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
// In the CYFR app's account window, with `app=1`, it is the app's sign-in
// (app_sign_in.js): the passkey proves the account, the app's key is added
// unless the account lists a key this computer holds, and the page ends
// there. There is no code to compare: the app drew the key and opened the
// page itself. A try that fails is made again from the start, and finds on
// the log whatever the last one landed.

import {listedOf, readAppSignIn} from "../app_sign_in.js"
import {refuse, unb64} from "../encoding.js"
import {keyOf} from "../identity.js"
import {deviceAdded, endAppSignIn, here, namedByPasskey, shortCode} from "./common.js"
import {$, attempt, only, say, words} from "../view.js"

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

/** The app's sign-in with a passkey: the account it proves, and the kid of the key this computer then holds on it. */
export async function signInWithPasskey(env, place, {known}, device) {
  const session = await namedByPasskey(env, place.directory)
  const {identifier, state} = session
  const listed = listedOf(state, [device.kid, ...known])
  if (!listed) await place.directory.append(identifier, await deviceAdded(env, session, device))
  return {identifier, kid: listed ?? device.kid}
}

function runApp(doc, env, place, app, device) {
  doc.title = "Sign in to the CYFR app"
  const recover = $(doc, "app-recover")
  recover.setAttribute("href", `recover${env.location.hash}`)
  only(doc, "app")
  const button = $(doc, "app-passkey")
  button.addEventListener("click", async () => {
    await attempt(doc, button, "app-error", async () => endAppSignIn(doc, env, app, await signInWithPasskey(env, place, app, device)))
    button.textContent = "Try again"
    recover.hidden = false
  })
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
    say(doc, "refused-text", words(error))
    only(doc, "refused")
    return
  }
  if (app) return runApp(doc, env, place, app, device)
  $(doc, "device-code").textContent = shortCode(device.kid)
  only(doc, "ask")

  const flow = adding(env, place, device)
  const send = async () => {
    await flow.send()
    only(doc, "added")
  }
  const button = $(doc, "add")
  button.addEventListener("click", () =>
    attempt(doc, button, "ask-error", async () => {
      if ((await flow.sign()) === "listed") return only(doc, "added")
      only(doc, "sending")
      await attempt(doc, $(doc, "retry"), "sending-error", send)
    })
  )
  const retry = $(doc, "retry")
  retry.addEventListener("click", () => attempt(doc, retry, "sending-error", send))
}
