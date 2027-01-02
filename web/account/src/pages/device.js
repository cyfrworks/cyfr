// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/device#<request>: the CYFR app signed in to the account of the
// passkey the person uses. The app opens the page with a key it made. The page
// has the passkey sign, hands what it signed to the app, and changes nothing
// itself: the app holds it to the account's log and sends it there.
//
// What is signed is one of two things, and never a challenge that somebody
// else drew up. Where the account's log lists a key of the app's already, it is
// that the passkey was used for this request (`asked`). Elsewhere it is the
// whole entry that puts the request's key on the account.
//
// An entry has its place in one account's log, so the page has to know whose
// it is first. This browser remembers the account and the passkey that were
// used here last (`remembered.js`), one just made among them: then the page
// says whose it is, and that passkey is asked once, and no other in its place:
// where the account's log lists it no more, nothing is signed, and the page
// says so and names nobody from then on. Where it remembers none, or
// somebody else is there, a first signature names the account, the page says
// whose it is, and a second one, by the same passkey, signs the entry. The page
// says before each what it is for, and before the second whose account the app
// comes into. An app that has an account takes no other's, so what this browser
// remembers of another is not gone by then, and nobody is offered an @name.
//
// Anybody can write a link here, with a key of their own in it, and whoever
// follows it lets that key into their account. So the page says who alone is to
// go on: whoever is signing in to the app there, which brought them. It names no
// button, since several of the app's lead here, and nothing that brings others: an
// invitation by a letter leads to the app, and the app here.
//
// What was signed is as good as the account's key to whoever sent the link. It
// goes to the app by the browser alone: it stands in no text, no address and no
// storage of this page, and the second way back is a button, over which no
// browser shows where it leads. Where no app takes the link a browser does
// nothing with it, but for one: Chrome on Linux asks to open `xdg-open` then,
// which may hand the link to another browser, and that one shows it. With the
// app there it asks to open CYFR, and a Chromium that is a Snap or a Flatpak
// `xdg-open` all the same. So the page says what its person is to go by
// (`browser_asks.js`): whether they have the app.
//
// The app takes an answer until the request's time ends. From then on the page
// asks for nothing and hands over nothing (`sign_in_over`). The time is by this
// browser's clock, which is the app's own.
//
// A person with no account, or no passkey here, goes on from here to the page
// that makes one, which carries the request (`new.js`, `recover.js`) and comes
// back here with it. Once it is over, the page's address no longer holds the
// request: loaded again, or found in the browser's history, it asks nobody
// anything.

import {refuse} from "../encoding.js"
import {asked, doneLink, noneLink, readRequest} from "../native_sign_in.js"
import {answer, parseFragment} from "../sign_in.js"
import {remembered} from "../remembered.js"
import {accountSaid, deviceAdded, endsForApp, here, namedByPasskey, shownName} from "./common.js"
import {$, attempt, focusOn, only, say, saidOnWays, words} from "../view.js"

/** How long the page waits for an account's name. From then on it shows the end of its identifier alone, and the name once that is there. */
const NAME_MS = 1000
/** What each signature is for, where the passkey is asked twice: the second of the account `whose`, as the page says it. */
const FIRST = "First: who you are."
const second = (whose) => `Once more: this lets the CYFR app into the account ${whose}.`

/** The request the page was opened with, read at `now`: throws `no_request` where there is none, `ends_too_late` for one that is none of the app's by its end, and `bad_link` for one that does not read. */
export async function readDevice(text, now) {
  if (text === "") refuse("no_request")
  try {
    return await readRequest(parseFragment(text), now)
  } catch (error) {
    return refuse(error.reason === "ends_too_late" ? "ends_too_late" : "bad_link")
  }
}

/** Go to this page with the app's request `text`, from the page that carried it. */
export const goToDevice = (env, text) => env.navigate(`device#${text}`)

/** Show `start-again`, the way back to the app, which begins the sign-in anew: `request` takes no answer any more. */
export function showWayToApp(doc, request) {
  const again = $(doc, "start-again")
  again.textContent = "Return to the CYFR app"
  again.setAttribute("href", noneLink(request))
  again.hidden = false
}

/** Whether the app takes no answer to `request` any more at `now`. */
export const isOver = (request, now) => now >= request.expiresAt

/** The session of the account `own` that this browser remembers, by its log as it is now: throws `unknown_passkey` where that lists the passkey no more. */
async function sessionOf(place, {identifier, key}) {
  const {state} = await place.directory.read(identifier)
  const passkey = state.keys.find((listed) => listed.kind === "passkey" && listed.credential_id === key.credential_id)
  return passkey ? {identifier, state, passkey} : refuse("unknown_passkey")
}

/**
 * What the passkey signs for `request`, as the app takes it back (`doneLink`).
 * `own` is the account and the passkey that are known beforehand, or null: then
 * `asks` is told before each signature what it is for, and `named` whose
 * account it is once that is known: it says so on the page, and resolves to what
 * it said, before anything is signed that changes the account.
 */
export async function signedFor(env, place, request, own, {asks = () => {}, named = ({identifier}) => identifier} = {}) {
  const inTime = () => {
    if (isOver(request, env.now())) refuse("sign_in_over")
  }
  const lists = ({state}) => state.keys.some(({kind, kid}) => kind === "device" && [request.device.kid, request.known].includes(kid))
  inTime()
  let session = own && (await sessionOf(place, own))
  if (session === null || lists(session)) {
    if (session === null) asks(FIRST)
    session = await namedByPasskey(env, place.directory, own, await asked(request))
    const {identifier} = session
    if (request.account && identifier !== request.account) refuse("other_account", {name: await shownName(place, request.account).catch(() => null)})
    inTime()
    const whose = await named({identifier, key: session.passkey})
    inTime()
    if (lists(session)) return {proof: answer({challenge: request.attempt}, session.answer)}
    asks(second(whose))
  }
  const entry = await deviceAdded(env, session, request.device)
  inTime()
  return {account: session.identifier, entry}
}

export async function run(doc, env) {
  let request
  let place
  let app = null
  try {
    request = await readDevice(env.location.hash.slice(1), env.now())
    app = endsForApp(doc, env, "device", {expiresAt: request.expiresAt, none: noneLink(request)})
    place = await here(env)
  } catch (error) {
    if (app?.isOver()) return
    say(doc, "refused-text", words(error))
    only(doc, "refused")
    return
  }
  for (const page of ["new", "recover"]) $(doc, `${page}-link`).setAttribute("href", `${page}#device=${env.location.hash.slice(1)}`)
  const memory = remembered(env.storage)
  let own = memory.account()
  if (own && request.account && own.identifier !== request.account) own = null
  /** Shows whose passkey is asked for next: the one this browser remembers, or whichever the person picks. */
  const shows = async () => {
    if (own) {
      const {identifier} = own
      const says = (called) => own?.identifier === identifier && ($(doc, "who-name").textContent = accountSaid({identifier, called}))
      const name = shownName(place, identifier).catch(() => identifier)
      says(await Promise.race([name, new Promise((over) => setTimeout(over, NAME_MS, identifier))]))
      name.then(says)
    }
    for (const id of ["who", "other-way"]) $(doc, id).hidden = own === null
    $(doc, "new-way").hidden = own !== null || request.account !== undefined
    // The one passkey that is asked for may be another than the phone's.
    $(doc, "phone-way").hidden = own !== null
  }
  const forgets = () => {
    if (own) memory.forget(own)
    own = null
    return shows()
  }
  await shows()
  if (app.isOver()) return
  only(doc, "ask")

  $(doc, "other").addEventListener("click", async () => {
    say(doc, "ask-error", "")
    await forgets()
    // To what is only read: an Enter that is still held presses what has the focus.
    focusOn($(doc, "ask-title"))
  })
  const use = $(doc, "use-passkey")
  use.addEventListener("click", () =>
    attempt(doc, use, "ask-error", async () => {
      try {
        const signed = await signedFor(env, place, request, own, {
          asks: (what) => say(doc, "touch", what),
          async named(account) {
            own = account
            memory.keep(account)
            await shows()
            return $(doc, "who-name").textContent
          }
        })
        memory.keep(own)
        app.hands(doneLink(request, signed))
      } catch (error) {
        // Nobody is asked to try again once it is over, whatever became of the passkey.
        if (app.isOver()) return
        // The account's own log alone says that the passkey asked for is gone: a service that knows nothing of the account says nothing of that.
        if (own && error.reason === "unknown_passkey") {
          const name = $(doc, "who-name").textContent
          await forgets()
          refuse("passkey_gone", {name})
        }
        await shows()
        throw saidOnWays(doc, error)
      } finally {
        say(doc, "touch", "")
      }
    })
  )
}
