// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/devices#: the keys of the account the person's passkey names
// (plan §7), listed by kind, short code and the date each was added. Each
// change is an entry signed by a second assertion, restricted to that
// passkey, over the entry: a new passkey added (`add_key`, made as the
// recovery page makes one) or another key removed (`remove_key`). A key
// never removes itself, so the passkey in use is listed without a Remove
// button: another passkey, a device or the recovery code removes it.

import {next} from "../identity.js"
import {addedAt, appendOnce, here, keyLabel, namedByPasskey, newPasskey, shortCode, signedByPasskey} from "./common.js"
import {$, attempt, keyRow, only, say, words} from "../view.js"

/** The account's keys as the page lists them. */
export function listing(session) {
  const at = addedAt(session.entries)
  return session.state.keys.map((key) => ({
    kid: key.kid,
    kind: key.kind,
    code: shortCode(key.kid),
    added: at.get(key.kid),
    current: key.kid === session.passkey.kid
  }))
}

/** The `remove_key` entry for `kid`, signed by the session's passkey. */
export function removal(env, session, kid) {
  return signedByPasskey(env, session, next(session.state, "remove_key", {kid}, {at: env.now(), signer: session.passkey.kid}))
}

/** The `add_key` entry for a new passkey labelled with the account's `name`, signed by the session's passkey. */
export async function addition(env, place, session, name) {
  const own = await newPasskey(env, place, session.identifier, name)
  return signedByPasskey(env, session, next(session.state, "add_key", own, {at: env.now(), signer: session.passkey.kid}))
}

export async function run(doc, env) {
  let place
  try {
    place = await here(env)
  } catch (error) {
    say(doc, "refused-text", words(error))
    only(doc, "refused")
    return
  }
  only(doc, "ask")
  let session = null
  // The entry last signed, for the change it makes (`add`, or the kid it
  // removes), sent again unchanged when that change is asked again, until
  // the log read after it shows it: after a lost response, or a read that
  // failed. A ceremony refused or cancelled signs nothing and keeps nothing.
  let pending = null

  const change = (button, what, signed) =>
    attempt(doc, button, "list-error", async () => {
      const retry = pending?.what === what
      if (!retry) pending = {what, entry: await signed()}
      session = {...session, ...(await appendOnce(place.directory, session.identifier, pending.entry, retry))}
      pending = null
      if (what === "add") $(doc, "passkey-name").value = ""
      draw()
    })

  const draw = () => {
    const rows = listing(session).map((key) =>
      keyRow(doc, keyLabel(key), {current: key.current, remove: (button) => change(button, key.kid, () => removal(env, session, key.kid))})
    )
    $(doc, "keys").replaceChildren(...rows)
    only(doc, "list")
  }

  const add = $(doc, "add-passkey")
  add.addEventListener("click", () => change(add, "add", () => addition(env, place, session, $(doc, "passkey-name").value.trim().toLowerCase())))

  const open = $(doc, "open")
  open.addEventListener("click", () =>
    attempt(doc, open, "ask-error", async () => {
      session = await namedByPasskey(env, place.directory)
      draw()
    })
  )
}
