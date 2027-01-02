// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The way to the CYFR app of a page that makes a passkey (`new.js`,
// `recover.js`): the app's request that the page which asks for one sent along,
// and how its person gets back there with it, or, where the app takes no answer
// any more, to the app, to begin again.

import {parseFragment, readRequest} from "../sign_in.js"
import {endsInTime, noneLink} from "../native_sign_in.js"
import {readApp} from "./app.js"
import {showLetIn} from "./let_in.js"
import {$} from "../view.js"

/**
 * The request of the app's in the page's `params`, read at `now`, or null for a
 * page that has none: `app=`, its sign-in, or a `request=` that lets a computer
 * in. `page` is where a passkey answers it, `expiresAt` its end, `none` the link
 * back to the app with no answer, and `shows` draws what it asks in the
 * element with that `id`. Throws as `readApp` does, and as a request reads.
 */
export function forApp(params, now) {
  const text = params.get("app")
  if (text !== null) {
    const request = readApp(text, now)
    return {
      page: `app#${text}`,
      expiresAt: request.expiresAt,
      none: noneLink(request),
      shows: (doc, id) => ($(doc, id).textContent = "Sign in to the CYFR app")
    }
  }
  const asked = params.get("request")
  const request = asked && readRequest(parseFragment(asked))
  if (request?.purpose !== "let_in") return null
  endsInTime(request.expires_at, now)
  return {page: `sign#${asked}`, expiresAt: request.expires_at, none: noneLink(request), shows: (doc, id) => showLetIn(doc, id, request)}
}

/** Show `start-again`, the way back to the app, which begins anew: it takes no answer to this request any more. */
export function showWayToApp(doc, {none}) {
  const again = $(doc, "start-again")
  again.textContent = "Return to the CYFR app"
  again.setAttribute("href", none)
  again.hidden = false
}
