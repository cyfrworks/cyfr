// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/devices#: the keys of the account the person's passkey names
// (plan §7), listed by kind, short code and the date each was added. Each
// change is an entry signed by a second assertion, restricted to that
// passkey, over the entry: a new passkey added (`add_key`, made as the
// recovery page makes one) or another key removed (`remove_key`). A key
// never removes itself, so the passkey in use is listed without a Remove
// button: another passkey, a device or the recovery code removes it.
//
// A new entry is made on the log as it is when the person presses, read
// again then. A signed entry is kept, and sent again unchanged when the
// same change is asked again, only while its outcome is unknown: its
// append got no answer, or the log could not be read after it. An answer
// that refuses it drops it, and a refused or cancelled ceremony keeps
// nothing.

import {refuse, unb64} from "../encoding.js"
import {next} from "../identity.js"
import {addedAt, appendOnce, here, keyLabel, namedByPasskey, newPasskey, ownName, shortCode, signedByPasskey} from "./common.js"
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

/**
 * The `add_key` entry for a new passkey labelled with the account's
 * `name`, signed by the session's passkey. The new passkey may replace
 * none the account lists: an authenticator that holds one of them, the one
 * in use among them, refuses to make it. Once it is made, a confirmation
 * that fails leaves it on the person's device and on no account:
 * `made_not_added` says so.
 */
export async function addition(env, session, name) {
  const listed = session.state.keys.filter((key) => key.kind === "passkey").map((key) => unb64(key.credential_id, 1, 1023))
  const own = await newPasskey(env, session.identifier, name, listed)
  const entry = next(session.state, "add_key", own, {at: env.now(), signer: session.passkey.kid})
  try {
    return await signedByPasskey(env, session, entry)
  } catch (_error) {
    return refuse("made_not_added")
  }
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
  // The entry kept while its outcome is unknown: `what` is `add` or the kid
  // it removes, and an addition's `name` the name it was made for.
  let pending = null

  // The log as it is now, which must still list the passkey in use.
  const reread = async () => {
    const read = await place.directory.read(session.identifier)
    if (!read.state.keys.some((key) => key.kid === session.passkey.kid)) refuse("unknown_passkey")
    session = {...session, ...read}
  }

  const send = async (retry) => {
    session = {...session, ...(await appendOnce(place.directory, session.identifier, pending.entry, retry, () => (pending = null)))}
    pending = null
  }

  // What the next press of Add a passkey does with a kept addition.
  const note = () =>
    say(doc, "add-note", pending?.what === "add" ? `Add a passkey with @${pending.name} sends the same addition again. It makes no new passkey.` : "")

  const remove = (button, kid) =>
    attempt(doc, button, "list-error", async () => {
      const retry = pending?.what === kid
      if (!retry) {
        pending = null
        await reread()
        if (!session.state.keys.some((key) => key.kid === kid)) return draw()
        pending = {what: kid, entry: await removal(env, session, kid)}
      }
      await send(retry)
      draw()
    }).then(note)

  const draw = () => {
    const rows = listing(session).map((key) => keyRow(doc, keyLabel(key), {current: key.current, remove: (button) => remove(button, key.kid)}))
    $(doc, "keys").replaceChildren(...rows)
    only(doc, "list")
  }

  const add = $(doc, "add-passkey")
  add.addEventListener("click", () =>
    attempt(doc, add, "list-error", async () => {
      const name = $(doc, "passkey-name").value.trim().toLowerCase()
      await ownName(place, session.identifier, name)
      const retry = pending?.what === "add" && pending.name === name
      if (!retry) {
        pending = null
        await reread()
        pending = {what: "add", name, entry: await addition(env, session, name)}
      }
      await send(retry)
      $(doc, "passkey-name").value = ""
      draw()
    }).then(note)
  )

  const open = $(doc, "open")
  open.addEventListener("click", () =>
    attempt(doc, open, "ask-error", async () => {
      session = await namedByPasskey(env, place.directory)
      draw()
    })
  )
}
