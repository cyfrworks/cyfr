// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/app#<request>: whoever is signing in to the CYFR app says who they
// are. The app opens the page with a number of its own, a passkey signs that
// number and no more, and the answer goes to the app, which holds it to the
// account's log. No account is changed here, and nothing is said of a computer:
// each CYFR lets a computer in by itself (`let_in.js`).
//
// The page knows nobody before they signed, and says then whose passkey it was.
// One that is on no account, or was taken off it, is told of here and goes to no
// app.
//
// Anybody can write a link here, and whoever follows it hands the answer to the
// app on their own computer, which did not ask and drops it. So the page says who
// alone is to go on: whoever is signing in to the app there, which brought them.
// It names no button, since several of the app's lead here, and nothing that brings
// others: an invitation by a letter leads to the app, and the app here.
//
// What was signed goes to the app by the browser alone: it stands in no text, no
// address and no storage of this page, and the second way back is a button, over
// which no browser shows where it leads. Where no app takes the link a browser does
// nothing with it, but for one: Chrome on Linux asks to open `xdg-open` then,
// which may hand the link to another browser, and that one shows it. With the
// app there it asks to open CYFR, and a Chromium that is a Snap or a Flatpak
// `xdg-open` all the same. So the page says what its person is to go by
// (`browser_asks.js`): whether they have the app.
//
// The app takes an answer until the request's time ends. From then on the page
// asks for nothing and hands over nothing. The time is by this browser's clock,
// which is the app's own.
//
// A person with no account, or no passkey here, goes on from here to the page
// that makes one, which carries the request (`new.js`, `recover.js`) and has that
// passkey answer it. Once it is over, the page's address no longer holds the
// request: loaded again, or found in the browser's history, it asks nobody
// anything.

import {refuse} from "../encoding.js"
import {asked, doneLink, noneLink, readRequest} from "../native_sign_in.js"
import {answer, parseFragment} from "../sign_in.js"
import {accountSaid, endsForApp, here, namedByPasskey, shownName} from "./common.js"
import {$, attempt, only, say, saidOnWays, words} from "../view.js"

/** The request the page was opened with, read at `now`: throws `no_request` where there is none, `ends_too_late` for one that is none of the app's by its end, and `bad_link` for one that does not read. */
export function readApp(text, now) {
  if (text === "") refuse("no_request")
  try {
    return readRequest(parseFragment(text), now)
  } catch (error) {
    return refuse(error.reason === "ends_too_late" ? "ends_too_late" : "bad_link")
  }
}

/** The link that hands the app the answer to its `request`, which `made`, an assertion over what it asks, is. */
export const saysWho = (request, made) => doneLink(answer({challenge: request.attempt}, made))

export async function run(doc, env) {
  const text = env.location.hash.slice(1)
  let request
  let place
  let app = null
  try {
    request = readApp(text, env.now())
    app = endsForApp(doc, env, "app", {expiresAt: request.expiresAt, none: noneLink(request)})
    place = await here(env)
  } catch (error) {
    if (app?.isOver()) return
    say(doc, "refused-text", words(error))
    only(doc, "refused")
    return
  }
  if (app.isOver()) return
  for (const page of ["new", "recover"]) $(doc, `${page}-link`).setAttribute("href", `${page}#app=${text}`)
  only(doc, "ask")
  const use = $(doc, "use-passkey")
  use.addEventListener("click", () =>
    attempt(doc, use, "ask-error", async () => {
      if (app.isOver()) return
      try {
        const {identifier, answer: made} = await namedByPasskey(env, place.directory, null, await asked(request))
        app.hands(saysWho(request, made))
        if (app.isOver()) return
        // Where the registry does not say the name, the end of the account's ID stands for it.
        const called = await shownName(place, identifier).catch(() => identifier)
        say(doc, "whose", `You are ${accountSaid({identifier, called})}.`)
      } catch (error) {
        // Nobody is asked to try again once it is over, whatever became of the passkey.
        if (!app.isOver()) throw saidOnWays(doc, error)
      }
    })
  )
}
