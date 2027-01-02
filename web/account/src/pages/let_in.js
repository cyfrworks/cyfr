// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/sign#<request> where it is asked that one computer is let in
// (`let_in`): the CYFR app on that computer opened the page, and the CYFR it
// waits at asks. A passkey signs the request as any, and the answer goes to the
// app alone, by the browser, as what is signed at the sign-in does
// (`app.js`): it stands in no text and no address of this page.
//
// The request names the CYFR, the computer's key, the app's own number and the
// time it ends, and whether the computer was removed there. All that is said of it
// here is in the page's own words, so a CYFR cannot word what its person is asked.
//
// Whoever follows somebody else's link and signs hands the answer to the app on
// their own computer, which did not ask and drops it: the CYFR hears it from the
// computer of that key and from no other. So there is nothing here to copy, and
// the page says who alone is to go on.
//
// It may be the first that anybody does with an @name: whoever has none, or no
// passkey here, goes on to the page that makes one, which answers the request with it.

import {refuse} from "../encoding.js"
import {endsInTime, letInLink, noneLink} from "../native_sign_in.js"
import {answer, digest} from "../sign_in.js"
import {answeredBy, endsForApp, shortCode} from "./common.js"
import {$, attempt, factRow, only, saidOnWays, showWays} from "../view.js"

/** The address a CYFR has by its private link (`is_private_host`, crates/prima/src/link.rs), which says nothing to anybody but by its end. */
const BY_LINK = /^http:\/\/h-[a-z2-7]{22}([a-z2-7]{4})\.localhost(?::\d+)?$/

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
  return end ? `${end}, by private link` : audience
}

/** Draw what `request` asks in the element `id`, its facts in `<id>-facts`, and under them what it gives in `<id>-by`. */
export function showLetIn(doc, id, request) {
  $(doc, id).textContent = request.removed ? "Let this removed computer back in?" : "Let this computer in?"
  $(doc, `${id}-facts`).replaceChildren(...[["CYFR", [calledHome(request.audience)]], ["Code", [shortCode(request.kid)]]].flatMap((fact) => factRow(doc, fact)))
  $(doc, `${id}-by`).textContent = "The CYFR app shows the same code. This computer can then read and do everything as you there, until you remove it."
}

/** The link that hands the app the passkey's answer to `request`: of any the person picks, or of `own` alone (`answeredBy`). */
export async function letInBy(env, request, own = null) {
  const made = await answeredBy(env, await digest(request), own)
  return made.identifier ? letInLink(answer(request, made)) : refuse("no_account")
}

/** The page for `request`, until the app has its answer. Throws `ends_too_late` for one that the app did not just open it with. */
export function letsIn(doc, env, request) {
  endsInTime(request.expires_at, env.now())
  const app = endsForApp(doc, env, "sign", {expiresAt: request.expires_at, none: noneLink(request)})
  if (app.isOver()) return
  showLetIn(doc, "what", request)
  $(doc, "care").hidden = false
  // A computer that was there before is somebody's who has an @name.
  showWays(doc, !request.removed)
  only(doc, "ask")
  const button = $(doc, "use-passkey")
  button.addEventListener("click", () =>
    attempt(doc, button, "ask-error", async () => {
      if (app.isOver()) return
      try {
        app.hands(await letInBy(env, request))
      } catch (error) {
        // Nobody is asked to try again once it is over, whatever became of the passkey.
        if (!app.isOver()) throw saidOnWays(doc, error)
      }
    })
  )
}
