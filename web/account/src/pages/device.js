// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/device#<request>: the CYFR app signed in to the account of the
// passkey the person picks. The app opens the page with a key it made and
// shows the key's name and code; the page shows the same two, and does nothing
// until the person says that they match. Anybody can write a link here, and
// whoever follows it sees no app: so the page asks whether they see it, and has
// them cancel where they do not, as where the two differ.
//
// A first assertion names the account, which is the app's own where the request
// names one: no other's is changed. When its log already lists a key of the
// app's as a device, the page adds nothing; otherwise it composes `add_key`,
// which a second assertion, restricted to that passkey, signs. The key itself
// signs nothing here.
//
// A person with no account, or no passkey here, goes on from the start to the
// page that makes one, which carries the request (`new.js`, `recover.js`) and
// comes back here with it: they compare the name and the code then, since
// nothing but "They match" lets a device in. Whoever comes back is named, by
// what that page left in this tab (`made.js`), and goes on with the passkey
// they made, that one alone, unless they say that they are somebody else.
// Nobody else is named: the page does not know who sits there. An app that has
// an account takes no other, so nobody is offered a new @name for it.
//
// The app takes an answer until the request's time ends. From then on the page
// asks for nothing and writes nothing (`sign_in_over`). The time is by this
// browser's clock, which is the app's own.
//
// The app may have called the sign-in off meanwhile. No server knows of an
// attempt, so the page cannot tell, and the key is then one that nobody holds:
// once this page has put it on the account it offers to take it off again, and
// keeps in this browser what the device calls itself, for the lists of the
// account's keys (`device_names.js`). Of a key that the log listed already it
// does neither. A log is public: whoever writes a link can name any key there,
// and would have the person rename or remove a device of theirs.
//
// The signed entry is kept, and sent again unchanged by the next press, only
// while its outcome is unknown (`appendOnce`). Whoever leaves then, or is late,
// is told whether the key is on their account, by its log, or that it may be.
//
// The page then leads back to the app, at a link that no request can change,
// and offers the same link to press, since a browser may hold back one that
// nobody pressed. What the app makes of it is its own: it reads the account's
// log. Its address no longer holds the request then: loaded again, or found in
// the browser's history, it asks nobody anything.

import {refuse} from "../encoding.js"
import {doneLink, grouped, noneLink, readRequest, shortCode} from "../native_sign_in.js"
import {parseFragment} from "../sign_in.js"
import {made} from "../made.js"
import {deviceNames} from "../device_names.js"
import {appendOnce, deviceAdded, here, namedByPasskey, removing, showAccount, shownName} from "./common.js"
import {$, attempt, focusOn, only, say, saidOnWays, showWays, words} from "../view.js"

/** The request the page was opened with, read at `now`: throws `no_request` where there is none, `ends_too_late` for one that is none of the app's by its end, and `bad_link` for one that does not read. */
export async function readDevice(text, now) {
  if (text === "") refuse("no_request")
  try {
    return await readRequest(parseFragment(text), now)
  } catch (error) {
    return refuse(error.reason === "ends_too_late" ? "ends_too_late" : "bad_link")
  }
}

/** Go to this page with the app's request `text`, which is `request`, once the page that carried it has made the person a passkey, of `account` (`made`'s `keep`). */
export function goToDevice(env, text, request, account) {
  made(env.tab).keep(request.attempt, account)
  env.navigate(`device#${text}`)
}

/** Show `start-again`, the way back to the app, which begins the sign-in anew: `request` takes no answer any more. */
export function showWayToApp(doc, request) {
  const again = $(doc, "start-again")
  again.textContent = "Return to the CYFR app"
  again.setAttribute("href", noneLink(request))
  again.hidden = false
}

/** Whether the app takes no answer to `request` any more at `now`. */
export const isOver = (request, now) => now >= request.expiresAt

/** The adding of `request`'s device to the account of the passkey the person picks, or of the one just made that `own()` answers. */
export function adding(env, place, request, own = () => null) {
  const {device, known, account: expected} = request
  // The entry that was sent and not refused, with who signed it.
  let kept = null
  const inTime = () => {
    if (isOver(request, env.now())) refuse("sign_in_over")
  }
  const directory = {
    ...place.directory,
    append(account, entry) {
      inTime()
      return place.directory.append(account, entry)
    }
  }
  return {
    /**
     * May be called again until it resolves: to the account and the kid of the
     * app's that it lists, the offered key's or `known`, and the `session` of
     * the passkey that answered. `isAdded` is whether an entry of this page's
     * put it there, and not an older one.
     */
    async add() {
      inTime()
      const retry = kept !== null
      if (!retry) {
        const session = await namedByPasskey(env, place.directory, own())
        const account = session.identifier
        if (expected && account !== expected) refuse("other_account", {name: await shownName(place, expected).catch(() => null)})
        inTime()
        const listed = [device.kid, known].find((kid) => session.state.keys.some((key) => key.kind === "device" && key.kid === kid))
        if (listed) return {account, kid: listed, session, isAdded: false}
        kept = {session, entry: await deviceAdded(env, session, device)}
      }
      const {session, entry} = kept
      const account = session.identifier
      await appendOnce(directory, account, entry, retry, () => (kept = null))
      // The app takes nothing any more, though the key is on the account by now.
      inTime()
      return {account, kid: device.kid, session, isAdded: true}
    },

    /** Whether an entry was sent of which nobody knows what became: the next press sends it again, whoever is meant by then. */
    isPending: () => kept !== null,

    /** Whether the entry that was sent put the key on its account: `null` where the log cannot be read. */
    async landed() {
      if (!kept) return false
      try {
        const {state} = await place.directory.read(kept.session.identifier)
        return state.keys.some((key) => key.kid === device.kid)
      } catch (_error) {
        return null
      }
    }
  }
}

export async function run(doc, env) {
  let request
  let place
  /** Ends at `section`, with the way back to the app. */
  const ends = (section, link) => {
    env.readdress("device")
    made(env.tab).drop()
    const back = $(doc, "return")
    back.setAttribute("href", link)
    back.hidden = false
    only(doc, section)
    back.focus()
  }
  try {
    request = await readDevice(env.location.hash.slice(1), env.now())
    if (isOver(request, env.now())) return ends("over", noneLink(request))
    place = await here(env)
  } catch (error) {
    say(doc, "refused-text", words(error))
    only(doc, "refused")
    return
  }
  const code = grouped(shortCode(request.device.kid))
  // Whoever wrote the link wrote it: it stands here alone, under a label, and in no sentence.
  $(doc, "device-name").textContent = request.name
  $(doc, "device-code").textContent = code
  for (const page of ["new", "recover"]) $(doc, `${page}-link`).setAttribute("href", `${page}#device=${env.location.hash.slice(1)}`)
  let own = made(env.tab).of(request.attempt)
  const other = $(doc, "other-way")
  /** Shows whose passkey is asked for next: the one just made, named, or whichever the person picks. */
  const shows = () => {
    if (own) showAccount(doc, "who", own)
    $(doc, "who").hidden = !own
    other.hidden = !own
    const isOpen = own === null && request.account === undefined
    showWays(doc, isOpen)
    // Alone it would be the one thing to press for whoever wants to get on, and
    // it lets a device in: it stands no higher than Cancel beside it then.
    $(doc, "match").className = isOpen ? "primary" : ""
    $(doc, "recover-way").hidden = own !== null
  }
  shows()
  only(doc, "ask")

  const add = adding(env, place, request, () => own)
  $(doc, "other").addEventListener("click", () => {
    made(env.tab).drop()
    own = null
    say(doc, "ask-error", "")
    shows()
    // To what is only read: an Enter that is still held presses what has the focus.
    focusOn($(doc, "ask-title"))
  })
  /** Ends with nobody signed in: at `section`, or, where the key is on the account or may be, where that is said. */
  const leaves = async (section) => {
    const landed = await add.landed()
    if (landed === false) return ends(section, noneLink(request))
    $(doc, "left-text").textContent = `${landed ? "This device is on your account all the same" : "This device may be on your account all the same"}. If you do not want it there, remove Device ${code}.`
    ends("left", noneLink(request))
    $(doc, "devices").focus()
  }
  /** Offers to take the key off again that this sign-in put on the account of `session`. */
  const offersRemoval = (session) => {
    const takeOff = removing(env, place, session, request.device.kid)
    const remove = $(doc, "remove")
    remove.addEventListener("click", () =>
      attempt(doc, remove, "remove-error", async () => {
        await takeOff()
        $(doc, "called-off").hidden = true
        ends("removed", noneLink(request))
      })
    )
    $(doc, "called-off").hidden = false
  }
  const match = $(doc, "match")
  match.addEventListener("click", () =>
    attempt(doc, match, "ask-error", async () => {
      try {
        const added = await add.add()
        const link = doneLink(request, added)
        ends("added", link)
        if (added.isAdded) {
          deviceNames(env.storage).keep(added.account, added.kid, request.name)
          offersRemoval(added.session)
        }
        env.navigate(link)
      } catch (error) {
        if (add.isPending()) other.hidden = true
        if (error.reason !== "sign_in_over") throw saidOnWays(doc, error)
        await leaves("over")
      }
    })
  )
  const cancel = $(doc, "cancel")
  cancel.addEventListener("click", () =>
    attempt(doc, cancel, "ask-error", async () => {
      await leaves("cancelled")
      if (!$(doc, "cancelled").hidden) env.navigate(noneLink(request))
    })
  )
}
