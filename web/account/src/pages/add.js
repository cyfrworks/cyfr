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

import {refuse, unb64} from "../encoding.js"
import {keyOf} from "../identity.js"
import {deviceAdded, here, namedByPasskey, shortCode} from "./common.js"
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

export async function run(doc, env) {
  let device
  let place
  try {
    const params = new URLSearchParams(env.location.hash.slice(1))
    device = await readDevice(params)
    place = await here(env)
  } catch (error) {
    say(doc, "refused-text", words(error))
    only(doc, "refused")
    return
  }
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
