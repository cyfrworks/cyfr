// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/sign#<request> where it is asked that one computer is let in
// (`let_in`): the CYFR app on that computer opened the page, and the CYFR it
// waits at asks. A passkey signs the request as any, and the answer goes to the
// app alone, by the browser, as what is signed at the sign-in does
// (`device.js`): it stands in no text and no address of this page.
//
// The request names the CYFR, the computer's key and the time it ends, and
// whether the computer was removed there. All that is said of it here is in the
// page's own words, so a CYFR cannot word what its person is asked.
//
// Whoever follows somebody else's link and signs hands the answer to the app on
// their own computer, which did not ask and drops it: the CYFR hears it from the
// computer of that key and from no other. So there is nothing here to copy, and
// the page says who alone is to go on.

import {refuse} from "../encoding.js"
import {endsInTime, noneLink} from "../native_sign_in.js"
import {answer, digest, fragment} from "../sign_in.js"
import {answeredBy, endsAt, shortCode} from "./common.js"
import {$, attempt, factRow, only, showWays} from "../view.js"

/** The address a CYFR has by its private link (`is_private_host`, crates/prima/src/link.rs), which says nothing to anybody but by its end. */
const BY_LINK = /^http:\/\/h-[a-z2-7]{22}([a-z2-7]{4})\.localhost(?::\d+)?$/

/** The link back to the app with the passkey's answer, by whose challenge it knows which CYFR asked. */
const letInLink = (signed) => `run.cyfr.app:/account/let-in?answer=${fragment(signed)}`

/**
 * What a person is told the CYFR at `audience` is: one by its private link as
 * their app writes it where it waits (`placeOf`, web/prism/shared/src/address.ts),
 * so that they tell two apart. It is of the address that is signed, so it is
 * never another CYFR's than the one that lets the computer in. What the app
 * calls it is not said: this page would have that from the link alone, and
 * whoever wrote the link could call any CYFR by any name.
 */
export const calledHome = (audience) => {
  const [, end] = BY_LINK.exec(audience) ?? []
  return end ? `Private link …${end}` : audience
}

/** The page for `request`, until the app has its answer. Throws `ends_too_late` for one that the app did not just open it with. */
export async function letsIn(doc, env, request) {
  endsInTime(request.expires_at, env.now())
  const none = noneLink({attempt: request.challenge})
  const isOver = () => env.now() >= request.expires_at
  const ends = (signed) => endsAt(doc, env, "sign", {isOver, none}, signed)
  if (isOver()) return ends()
  $(doc, "what").textContent = request.removed ? "Let this removed computer back in?" : "Let this computer in?"
  $(doc, "what-facts").replaceChildren(...[["CYFR", [calledHome(request.audience)]], ["Code", [shortCode(request.kid)]]].flatMap((fact) => factRow(doc, fact)))
  $(doc, "what-by").textContent = "It can then read and do everything as you there, until you remove it."
  $(doc, "care").hidden = false
  $(doc, "recover-way").hidden = true
  showWays(doc, false)
  only(doc, "ask")
  const button = $(doc, "use-passkey")
  button.addEventListener("click", async () => {
    let signed
    await attempt(doc, button, "ask-error", async () => {
      if (isOver()) return
      try {
        const made = await answeredBy(env, await digest(request))
        if (!made.identifier) refuse("no_account")
        signed = letInLink(answer(request, made))
      } catch (error) {
        // Nobody is asked to try again once it is over, whatever became of the passkey.
        if (!isOver()) throw error
      }
    })
    if (signed !== undefined || isOver()) ends(signed)
  })
}
