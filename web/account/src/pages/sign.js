// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/sign#<request>: a CYFR's request signed with the
// passkey the person picks, and the answer sent to the request's
// `return`. The page names no account (the browser's passkey picker does)
// and sends nothing to its own server. It signs in, confirms a change and lets
// a computer in, whose answer goes to the app there (`let_in.js`), and
// signs nothing for a registry: whoever gets such a signature can use it, so
// the account's own pages alone ask for one (`publishing.js`). The recovery
// code is offered for as long as the request lasts, its page carrying it
// (`recover.js`): a passkey this browser holds may be on no account, which the
// CYFR alone finds. A sign-in has the way of somebody with no account beside
// the passkey, from the start and no smaller (`showWays`): it leads to the page
// that makes one, which carries the request too (`new.js`).

import {refuse} from "../encoding.js"
import {answeredBy} from "./common.js"
import {answer, digest, fragment, named, parseFragment, readRequest} from "../sign_in.js"
import {$, attempt, factRow, only, saidOnWays, showWays, tell} from "../view.js"
import {letsIn} from "./let_in.js"

/**
 * Draw `request` where a person decides on it: what it asks in the element
 * `id`, a sign-in or the change it signs (`change`, `named`'s answer), whose
 * facts are in `<id>-facts`, and under them, in `<id>-by`, the CYFR that asks
 * and gets the answer. A CYFR is called by its address here and everywhere on
 * these pages: whoever wrote the request wrote that, and whose it is, or where,
 * no page can know.
 */
export function showAsked(doc, id, request, change) {
  $(doc, id).textContent = change ? change.what : `Sign in to ${request.audience}`
  $(doc, `${id}-facts`).replaceChildren(...(change ? change.facts : []).flatMap((fact) => factRow(doc, fact)))
  $(doc, `${id}-by`).textContent = `Asked by ${request.audience}, where your answer goes. Close this page if you did not expect that.`
}

/** Whether the time of `request` has passed at `now`. */
export const isLate = (request, now) => now >= request.expires_at

/** `request` while its time at `now` has not passed: throws `expired`, carrying the request. */
function current(request, now) {
  if (isLate(request, now)) refuse("expired", {request})
  return request
}

/** The request a fragment carries whose answer goes back to the CYFR that asks, refused when malformed (`bad_link`), where it lets a computer in, which only this page asks, or past its expiry at `now`. */
export function readSigned(text, now) {
  const request = readRequest(parseFragment(text))
  if (request.purpose === "let_in") refuse("bad_link")
  return current(request, now)
}

/**
 * Go to `request`'s return with the answer `answered()` resolves to, its
 * URL, if the request's time lasts until then: a prompt left waiting past
 * it sends nothing.
 */
export async function goBack(request, env, answered) {
  current(request, env.now())
  // Once it is over that is said, whatever became of the passkey: nobody is asked to try again.
  const url = await answered().finally(() => current(request, env.now()))
  env.navigate(url)
}

/**
 * Sign `request` and resolve to the URL the browser goes to: its `return`
 * with the answer in the fragment. With `made`, a passkey this page has just
 * added (`{identifier, key}`), that one alone is asked, and the answer names
 * its account.
 */
export async function sign(request, env, made = null) {
  // A change that is not said, or is not the one the request signs, is never signed.
  await named(request)
  const challenge = await digest(request)
  const assertion = await answeredBy(env, challenge, made)
  if (!assertion.identifier) refuse("no_account")
  return `${request.return}#${fragment(answer(request, assertion))}`
}

export async function run(doc, env) {
  let request
  try {
    request = readRequest(parseFragment(env.location.hash.slice(1)))
    if (request.purpose === "let_in") return await letsIn(doc, env, request)
    current(request, env.now())
    // Nothing to press is shown before the change is: a record is drawn, or
    // refuses the request, once it is found to be the one it signs or not.
    showAsked(doc, "what", request, await named(request))
  } catch (error) {
    tell(doc, "refused-text", error, request)
    only(doc, "refused")
    return
  }
  $(doc, "recover-link").setAttribute("href", `recover#request=${env.location.hash.slice(1)}`)
  $(doc, "new-link").setAttribute("href", `new#request=${env.location.hash.slice(1)}`)
  // A change is signed by somebody who has an @name.
  showWays(doc, request.purpose === "sign_in")
  only(doc, "ask")
  const button = $(doc, "use-passkey")
  button.addEventListener("click", () =>
    attempt(doc, button, "ask-error", async () => {
      try {
        await goBack(request, env, () => sign(request, env))
      } catch (error) {
        // Nobody goes on with a request past its time, in whatever way.
        if (error.detail?.request) for (const id of ["ways", "recover-way", "what-by"]) $(doc, id).hidden = true
        throw saidOnWays(doc, error)
      }
    })
  )
}
