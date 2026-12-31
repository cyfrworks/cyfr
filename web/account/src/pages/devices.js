// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/devices#: the keys of the account the person's passkey names
// (plan §7), listed by maker or short code and when each was added. Each
// change is an entry signed by a second assertion, restricted to that
// passkey, over the entry: a new passkey added (`add_key`, made as the
// recovery page makes one) or another key removed (`remove_key`). A key
// never removes itself, so the passkey in use is listed without a Remove
// button: another passkey or the recovery code removes it.
//
// A new entry is made on the log as it is when the person presses, read
// again then. A signed entry is kept, and sent again unchanged when the
// same change is asked again, only while its outcome is unknown: its
// append got no answer the page can read, or the log could not be read
// after it. The account service's refusal drops it, and a refused or
// cancelled ceremony keeps nothing. A kept entry another change has since
// overtaken meets that refusal (`stale_head`) on its next try, unless the
// log read first shows it landed.

import {refuse, unb64} from "../encoding.js"
import {next} from "../identity.js"
import {appendOnce, here, listing, namedByPasskey, newPasskey, shownName, signedByPasskey} from "./common.js"
import {$, attempt, keyRow, only, say, words} from "../view.js"

/** The `remove_key` entry for `kid`, signed by the session's passkey. */
export function removal(env, session, kid) {
  return signedByPasskey(env, session, next(session.state, "remove_key", {kid}, {at: env.now(), signer: session.passkey.kid}))
}

/**
 * The `add_key` entry for a new passkey shown as the account's `name`
 * (`shownName`), signed by the session's passkey. The new passkey may replace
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
  // The entries kept while their outcome is unknown, by the change each
  // makes: `add`, or the kid it removes.
  // Each is kept apart from the others: one change's ceremony or refusal
  // leaves another's entry as it was.
  const kept = new Map()

  // The log as it is now, which must still list the passkey in use.
  const reread = async () => {
    const read = await place.directory.read(session.identifier)
    if (!read.state.keys.some((key) => key.kid === session.passkey.kid)) refuse("unknown_passkey")
    session = {...session, ...read}
  }

  const send = async (what, retry) => {
    const read = await appendOnce(place.directory, session.identifier, kept.get(what), retry, () => kept.delete(what))
    kept.delete(what)
    session = {...session, ...read}
  }

  // What the next press of Add a passkey does with a kept addition.
  const note = () => say(doc, "add-note", kept.has("add") ? "Press Add a passkey again to add the one you made." : "")

  const remove = (button, kid) =>
    attempt(doc, button, "list-error", async () => {
      const retry = kept.has(kid)
      if (!retry) {
        await reread()
        if (!session.state.keys.some((key) => key.kid === kid)) return draw()
        kept.set(kid, await removal(env, session, kid))
      }
      await send(kid, retry)
      draw()
    }).then(note)

  const draw = () => {
    const rows = listing(session, session.passkey.kid).map((key) => keyRow(doc, key, (button) => remove(button, key.kid)))
    $(doc, "keys").replaceChildren(...rows)
    only(doc, "list")
  }

  const add = $(doc, "add-passkey")
  add.addEventListener("click", () =>
    attempt(doc, add, "list-error", async () => {
      const retry = kept.has("add")
      if (!retry) {
        await reread()
        kept.set("add", await addition(env, session, await shownName(place, session.identifier)))
      }
      await send("add", retry)
      draw()
    }).then(note)
  )

  const open = $(doc, "open")
  open.addEventListener("click", () =>
    attempt(doc, open, "ask-error", async () => {
      session = await namedByPasskey(env, place.directory)
      draw()
      // The list stands without the name, where the registry does not answer.
      shownName(place, session.identifier).then((name) => say(doc, "whose", name), () => {})
    })
  )
}
