// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/device#<request>: the CYFR app signed in to the account of the
// passkey the person picks. The app opens the page with a key it made and
// shows the key's name and code; the page shows the same two, and does nothing
// until the person says that they match, since anybody can write a link here. A
// first assertion names the account. When its log already lists a key of the
// app's as a device, the page adds nothing; otherwise it composes `add_key`,
// which a second assertion, restricted to that passkey, signs. The key itself
// signs nothing here.
//
// The signed entry is kept, and sent again unchanged by the next press, only
// while its outcome is unknown (`appendOnce`).
//
// A person with no account, or no passkey here, goes on from the start to the
// page that makes one, which carries the request (`new.js`, `recover.js`) and
// comes back here with it.
//
// The page then leads back to the app, at a link that no request can change,
// and offers the same link to press, since a browser may hold back one that
// nobody pressed. What the app makes of it is its own: it reads the account's
// log.

import {refuse} from "../encoding.js"
import {doneLink, grouped, noneLink, readRequest, shortCode} from "../native_sign_in.js"
import {parseFragment} from "../sign_in.js"
import {appendOnce, deviceAdded, here, namedByPasskey} from "./common.js"
import {$, attempt, only, say, words} from "../view.js"

/** The request the page was opened with: throws `no_request` where there is none, and `bad_link` for one that does not read. */
export async function readDevice(text) {
  if (text === "") refuse("no_request")
  try {
    return await readRequest(parseFragment(text))
  } catch (_error) {
    return refuse("bad_link")
  }
}

/** Go to this page with the app's request `text`, once the page that carried it has made the person a passkey. */
export const goToDevice = (env, text) => env.navigate(`device#${text}`)

/**
 * The adding of `device`, which may be called again until it resolves: to the
 * account and the kid of the app's that it lists, the offered key's or
 * `known`.
 */
export function adding(env, place, {device, known}) {
  let kept = null
  return async () => {
    const retry = kept !== null
    if (!retry) {
      const session = await namedByPasskey(env, place.directory)
      const account = session.identifier
      const listed = [device.kid, known].find((kid) => session.state.keys.some((key) => key.kind === "device" && key.kid === kid))
      if (listed) return {account, kid: listed}
      kept = {account, entry: await deviceAdded(env, session, device)}
    }
    const {account, entry} = kept
    await appendOnce(place.directory, account, entry, retry, () => (kept = null))
    return {account, kid: device.kid}
  }
}

export async function run(doc, env) {
  let request
  let place
  try {
    request = await readDevice(env.location.hash.slice(1))
    place = await here(env)
  } catch (error) {
    say(doc, "refused-text", words(error))
    only(doc, "refused")
    return
  }
  $(doc, "device-name").textContent = request.name
  $(doc, "device-code").textContent = grouped(shortCode(request.device.kid))
  for (const page of ["new", "recover"]) $(doc, `${page}-link`).setAttribute("href", `${page}#device=${env.location.hash.slice(1)}`)
  only(doc, "ask")

  const goBack = (section, link) => {
    const back = $(doc, "return")
    back.setAttribute("href", link)
    back.hidden = false
    only(doc, section)
    back.focus()
    env.navigate(link)
  }
  const add = adding(env, place, request)
  const match = $(doc, "match")
  match.addEventListener("click", () => attempt(doc, match, "ask-error", async () => goBack("added", doneLink(request, await add()))))
  $(doc, "cancel").addEventListener("click", () => goBack("cancelled", noneLink(request)))
}
