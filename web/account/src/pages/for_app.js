// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The way to the CYFR app of a page that makes a passkey (`new.js`,
// `recover.js`): the app's request that the page which asks for one sent along.
// The passkey just made answers it, and no other, as it answers a CYFR's request
// there: so its person reads first that it is there, and then what it signs.

import {parseFragment, readRequest} from "../sign_in.js"
import {asked, endsInTime, noneLink} from "../native_sign_in.js"
import {readApp, saysWho} from "./app.js"
import {answeredBy, endsForApp} from "./common.js"
import {letInBy, showLetIn} from "./let_in.js"
import {$} from "../view.js"

/**
 * The request of the app's in the page's `params`, read at `now`, or null for a
 * page that has none: `app=`, its sign-in, or a `request=` that lets a computer
 * in. `page` is where any passkey answers it, `expiresAt` its end, `none` the link
 * back to the app with no answer, `shows` draws what it asks in the element with
 * that `id`, and `answers` resolves to the link that hands the app the answer of
 * the passkey `made`. Throws as `readApp` does, and as a request reads.
 */
export function forApp(params, now) {
  const text = params.get("app")
  if (text !== null) {
    const request = readApp(text, now)
    return {
      page: `app#${text}`,
      expiresAt: request.expiresAt,
      none: noneLink(request),
      shows: (doc, id) => ($(doc, id).textContent = "Sign in to the CYFR app"),
      answers: async (env, made) => saysWho(request, await answeredBy(env, await asked(request), made))
    }
  }
  const signs = params.get("request")
  const request = signs && readRequest(parseFragment(signs))
  if (request?.purpose !== "let_in") return null
  endsInTime(request.expires_at, now)
  return {
    page: `sign#${signs}`,
    expiresAt: request.expires_at,
    none: noneLink(request),
    shows: (doc, id) => showLetIn(doc, id, request),
    answers: (env, made) => letInBy(env, request, made)
  }
}

/**
 * The page's end, once its passkey is made and the section stands that asks for
 * it: what `endsForApp` answers, with `over` the section shown where the time runs
 * out first. Who is to go on is said in `care`.
 */
export function goesToApp(doc, env, {page, expiresAt, none}, over) {
  $(doc, "care").hidden = false
  return endsForApp(doc, env, page.split("#")[0], {expiresAt, none, over})
}

/** Show `start-again`, the way back to the app, which begins anew: it takes no answer to this request any more. */
export function showWayToApp(doc, {none}) {
  const again = $(doc, "start-again")
  again.textContent = "Return to the CYFR app"
  again.setAttribute("href", none)
  again.hidden = false
}
