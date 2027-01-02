// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/passkeys#: the passkeys of the account the person's passkey names,
// listed by maker and when each was added. Of their computers it says where they
// are, which is in each CYFR: an account knows none. Each
// change is an entry signed by a second assertion, restricted to that
// passkey, over the entry: a new passkey added (`add_key`, made as the
// recovery page makes one) or another one removed (`remove_key`). One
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
//
// A passkey makes no recovery code, so whoever lost theirs gets no other. Once
// the last one is a week old the page asks whether they still have it, until
// they answer, and says to whoever has not what is so. It never asks for the
// code itself.
//
// A passkey that something else removed meanwhile signs nothing more: its
// account's list goes, and the page asks for a passkey again.

import {refuse} from "../encoding.js"
import {next} from "../identity.js"
import {checkRoom} from "../network.js"
import {appendOnce, here, listedPasskeys, listing, namedByPasskey, newPasskey, removing, shownName, signedByPasskey, stillListed} from "./common.js"
import {codeAsked} from "../code_asked.js"
import {$, attempt, focusOn, keyRow, only, say, showRows, tell, words} from "../view.js"

/** How old a recovery code is before it is asked after: whoever just saved it knows where it is. */
export const CODE_ASKED_MS = 7 * 24 * 60 * 60 * 1000

/** When the last recovery code of the log `entries` was made. */
const codeMade = (entries) => entries.findLast(({kind}) => ["genesis", "recover", "add_recovery"].includes(kind)).at

/**
 * The `add_key` entry for a new passkey shown as the account's `name`, signed
 * by the session's passkey, for which the person is asked once the new one is
 * `made()`. The new passkey may replace
 * none the account lists: an authenticator that holds one of them, the one
 * in use among them, refuses to make it. Once it is made, a confirmation
 * that fails leaves it on the person's device and on no account:
 * `made_not_added` says so.
 */
export async function addition(env, session, name, made = () => {}) {
  const own = await newPasskey(env, session.identifier, name, listedPasskeys(session.state))
  const entry = next(session.state, "add_key", own, {at: env.now(), signer: session.passkey.kid})
  made()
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
  // The addition kept while its outcome is unknown, and the removal of each
  // key, which keeps its own (`removing`): one change's ceremony or refusal
  // leaves another's entry as it was.
  let kept = null
  const removals = new Map()

  // What the next press of Add a passkey does with a kept addition.
  const note = () => say(doc, "add-note", kept ? "Press Add a passkey again to add the one you made." : "")

  // `action` of `button` on the list, which goes with the passkey in use.
  const act = (button, action) =>
    attempt(doc, button, "list-error", async () => {
      try {
        await action()
      } catch (error) {
        if (error.reason !== "unknown_passkey") throw error
        session = null
        kept = null
        removals.clear()
        for (const id of ["code-kept", "code-lost"]) $(doc, id).hidden = true
        only(doc, "ask")
        tell(doc, "ask-error", error)
      }
    }).then(note)

  const remove = (button, kid) =>
    act(button, async () => {
      if (!removals.has(kid)) removals.set(kid, removing(env, place, session, kid))
      session = {...session, ...(await removals.get(kid)())}
      draw()
      say(doc, "removed-note", "Removed. Was your recovery code with it, on paper or in a file? Then whoever has it can still open your account. If you have it too, use it and press Replace everything.")
      $(doc, "removed-way").hidden = false
    })

  const draw = () => {
    const rows = listing(session, session.passkey.kid).map((key) => keyRow(doc, key, (button) => remove(button, key.kid)))
    showRows(doc, rows)
    const at = codeMade(session.entries)
    $(doc, "code-question").hidden = env.now() - at < CODE_ASKED_MS || memory.answered(session.identifier, at)
    say(doc, "removed-note", "")
    $(doc, "removed-way").hidden = true
    only(doc, "list")
  }

  const memory = codeAsked(env.storage)
  for (const [id, says] of [["code-yes", "code-kept"], ["code-no", "code-lost"]]) {
    $(doc, id).addEventListener("click", () => {
      memory.answers(session.identifier, codeMade(session.entries))
      $(doc, "code-question").hidden = true
      $(doc, says).hidden = false
      focusOn($(doc, says))
    })
  }

  const add = $(doc, "add-passkey")
  add.addEventListener("click", () =>
    act(add, async () => {
      const retry = kept !== null
      if (!retry) {
        session = {...session, ...(await stillListed(place, session))}
        checkRoom(session.entries, false)
        const confirms = () => say(doc, "add-note", "Now confirm with the passkey in use.")
        // Where the registry does not say the name, the passkey is made all the same.
        const name = await shownName(place, session.identifier).catch(() => session.identifier)
        kept = await addition(env, session, name, confirms)
      }
      let read
      try {
        read = await appendOnce(place.directory, session.identifier, kept, retry, () => (kept = null))
      } catch (error) {
        // Refused for good, the passkey is on their device and on no account. Where
        // the log is full, another one is as well.
        if (kept === null && error.reason !== "log_full") refuse("made_not_added")
        throw error
      }
      kept = null
      session = {...session, ...read}
      draw()
    })
  )

  const open = $(doc, "open")
  open.addEventListener("click", () =>
    attempt(doc, open, "ask-error", async () => {
      session = await namedByPasskey(env, place.directory)
      draw()
      // The list stands without the name, where the registry does not answer.
      const {identifier} = session
      say(doc, "whose", "")
      shownName(place, identifier).then((name) => session?.identifier === identifier && say(doc, "whose", name), () => {})
    })
  )
}
