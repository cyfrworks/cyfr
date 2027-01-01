// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The pages' few DOM helpers and the one place their words for a refusal
// live. A page's HTML holds every section it can show; the script shows
// one at a time and fills in text, never HTML.

import {Refusal} from "./encoding.js"
import {Unreachable} from "./network.js"

const WORDS = {
  unreachable: "CYFR could not be reached. Check your connection and try again.",
  expired: "This request has expired.",
  too_large: "This link does not work here.",
  invalid_fragment: "This link does not work here.",
  bad_link: "This link does not work here.",
  sign_in_over: "This sign-in ran out of time. Start it again in the CYFR app.",
  ends_too_late: "The CYFR app did not just make this link. Start again in the app. If you did not start there, close this page.",
  no_request: "The CYFR app opens this page when you sign in there.",
  bad_config: "This page is not set up correctly. Try again later.",
  gone: "This account no longer exists.",
  not_found: "This account is not known here.",
  never_finished: "This passkey is for an account that was never finished. Delete it in your password manager and use your other one, or get your @name again.",
  unfinished: "This account is not finished yet. Go back to “Get your @name” in this browser and finish there.",
  no_such_account: "No account was found for this passkey. If you saved a recovery code for it, finish in the browser you began in. If not, use another passkey, or get your @name again.",
  code_of_none: "No account was found for this recovery code. If you were still getting your @name, go back to “Get your @name” in the browser you began in and type the code there.",
  no_account: "That passkey does not belong to an account here.",
  unverified: "This account cannot be used here: its list of keys does not check out.",
  spoiled: "This account was changed by a device alone, so it cannot be used as it is. Use your recovery code and replace everything.",
  unknown_passkey: "That passkey was removed. Use another one. If every passkey is lost, use your recovery code.",
  not_proven: "That passkey could not be checked. Try again.",
  name_taken: "That name is taken. Choose another.",
  name_reserved: "That name is reserved. Choose another.",
  name_empty: "Type your @name.",
  name_invalid: "Use lowercase letters, digits and single hyphens, 39 at most.",
  policy_changed: "The terms changed. Accept them to finish.",
  code_empty: "Type your recovery code.",
  not_a_code: "That is not a recovery code. Check what you typed.",
  typo: "That recovery code has a typo. Check each group.",
  code_replaced: "That recovery code no longer works.",
  other_code: "That recovery code is for another account.",
  codes_full: "Your account has 8 recovery codes, the most it can have. To start again with one, press Replace everything.",
  stale_head: "Your account changed meanwhile. Start again.",
  duplicate_key: "That is already on your account.",
  cancelled: "The passkey was not used. Try again.",
  none_yet: "No passkey was used. If you are new to CYFR, get your @name first. If you already have an @name, try again, or use another passkey, such as the one on your phone. If every passkey is lost, use your recovery code.",
  none_picked: "No passkey was used. Try again, or use another one, such as the one on your phone. If every passkey is lost, use your recovery code.",
  made_not_added:
    "A new passkey was made on your device but was not added to your account, so it signs in nowhere. Press Add a passkey to try again, or delete that passkey from your device.",
  already_held: "You have a passkey there already. Choose another password manager, device or security key. If you have none, use your recovery code.",
  held_here: "This account has a passkey there already. Try to use that one, or choose another device or a security key.",
  timed_out: "That took too long. Try again.",
  label_empty: "Give the key a name.",
  label_invalid: "Use plain letters, digits and signs for the name, 64 at most.",
  perhaps_made: "No answer came, so the key may have been made. Look again before you make another.",
  perhaps_ended: "No answer came, so the key may have ended. Look again.",
  not_your_namespace: "You may not publish under that name any more.",
  namespace_reserved: "Nothing can be published under that name now.",
  banned: "This account may not publish.",
  no_public_key: "This browser's passkeys do not work here. Use Safari, Chrome or Firefox.",
  rate_limited: "Too many tries. Wait a minute and try again."
}

// A link whose request is none: a field that is not there, is no such one, or is
// not what it has to be, as a way back that is another CYFR's.
const MALFORMED = ["missing_field", "unknown_field", "invalid_field", "wrong_protocol"]

// A confirmation whose change cannot be shown whole: no title, no record, or one
// that is not the one signed or does not read (sign_in.js).
const UNSHOWN = "This page cannot show the whole change it is asked to sign, so nothing can be signed here."

/** The plain words for what went wrong, with `request`, where there is one, as what it went wrong with. */
export function words(error, request) {
  if (error instanceof Unreachable) return WORDS.unreachable
  if (error instanceof Refusal && ["record", "title"].includes(error.detail.field)) return request ? `${UNSHOWN} Ask for the change again at ${request.audience}.` : UNSHOWN
  if (error instanceof Refusal && error.reason === "rate_limited" && error.detail.wait) return tooMany(error.detail.wait)
  if (error instanceof Refusal && MALFORMED.includes(error.reason)) return WORDS.bad_link
  if (error instanceof Refusal && error.reason === "other_account") return `The CYFR app belongs to ${error.detail.name ?? "another account"}. Use a passkey of that account, or choose “Use another account” in the app.`
  if (error instanceof Refusal && error.reason === "code_of_another") return `That recovery code is for another account than the CYFR app’s. Type the code of ${error.detail.name ?? "the app’s account"}, or choose “Use another account” in the app.`
  if (error instanceof Refusal) return WORDS[error.reason] ?? "Something went wrong. Try again."
  if (refusedPasskey(error)) return WORDS.cancelled
  if (error?.name === "InvalidStateError") return WORDS.already_held
  return "Something went wrong. Try again."
}

/** The longest a button is held for, in seconds: nobody sits out a longer wait. */
export const LONGEST_HOLD_S = 60 * 60

/** The words for a server that said to wait `seconds`: the time, never less than it is. */
function tooMany(seconds) {
  if (seconds > LONGEST_HOLD_S) return "Too many tries. Come back later."
  const [count, unit] = seconds <= 90 ? [seconds, "second"] : [Math.ceil(seconds / 60), "minute"]
  return `Too many tries. Try again in ${count} ${unit}${count === 1 ? "" : "s"}.`
}

export const $ = (doc, id) => doc.getElementById(id)

// The buttons held for a server's wait, each by when that ends, and the
// elements that say one, each by the wait it says.
const waiting = new WeakMap()
const waitSaid = new WeakMap()

/**
 * Show the section `id` of `doc` and hide its siblings in `main`. From one
 * section to another the tab takes the new one's heading as its title and the
 * keyboard's focus goes there, since what had it is gone. The page's first
 * section, and one that is only drawn anew, leave both as they are.
 */
export function only(doc, id) {
  const sections = [...doc.querySelectorAll("main > section")]
  const from = sections.find((section) => !section.hidden)
  for (const section of sections) section.hidden = section.id !== id
  if (!from || ["opening", id].includes(from.id)) return
  const heading = sections.find((section) => section.id === id).querySelector("h1")
  doc.title = heading.textContent
  focusOn(heading)
}

export function say(doc, id, text) {
  const element = $(doc, id)
  waitSaid.delete(element)
  element.textContent = text
  element.hidden = text === ""
}

/**
 * Say what went wrong, with `request` where there is one, in the element `id`,
 * with the way back to the CYFR of a request past its time, which the error
 * then carries.
 */
export function tell(doc, id, error, request) {
  say(doc, id, words(error, request))
  if (error.detail?.request) showWayBack(doc, error.detail.request)
}

/** Show `start-again`, the way back to the CYFR that sent `request`, which it names. */
export function showWayBack(doc, request) {
  const again = $(doc, "start-again")
  again.textContent = `${request.purpose === "sign_in" ? "Start again at" : "Go back to"} ${request.audience}`
  again.setAttribute("href", request.return)
  again.hidden = false
}

/**
 * A passkey the browser refused: the person cancelled, or this browser
 * holds no passkey the page may use, which the page cannot tell apart.
 */
export const refusedPasskey = (error) => error?.name === "NotAllowedError" || error?.name === "AbortError"

/**
 * Hold `buttons` for as long as the server that refused with `error`, said in
 * the element `errorId`, said to wait, and say there when the time is over,
 * unless something else is said there by then. A wait past `LONGEST_HOLD_S`
 * holds nothing.
 */
export function holdFor(doc, buttons, errorId, error) {
  const wait = error.reason === "rate_limited" ? error.detail.wait : undefined
  if (!wait || wait > LONGEST_HOLD_S) return
  const held = {until: Date.now() + wait * 1000}
  for (const button of buttons) {
    waiting.set(button, held)
    button.setAttribute("aria-disabled", "true")
  }
  const element = $(doc, errorId)
  waitSaid.set(element, held)
  setTimeout(() => {
    for (const button of buttons) {
      if (waiting.get(button) !== held) continue
      waiting.delete(button)
      button.removeAttribute("aria-disabled")
    }
    if (waitSaid.get(element) === held) say(doc, errorId, "You can try again now.")
  }, wait * 1000)
}

/**
 * Whether `button` is held for a server's wait: a press says in the element
 * `errorId` how much of it is left. One whose wait is over is free at the
 * press: a browser runs no timer while the computer sleeps.
 */
export function stillWaits(doc, button, errorId) {
  const held = waiting.get(button)
  if (!held) return false
  const left = held.until - Date.now()
  if (left <= 0) {
    waiting.delete(button)
    button.removeAttribute("aria-disabled")
    return false
  }
  say(doc, errorId, tooMany(Math.ceil(left / 1000)))
  waitSaid.set($(doc, errorId), held)
  return true
}

/**
 * Run the `action` of `button`, showing what went wrong in the element
 * `errorId`. One runs at a time: until it is over the page's other buttons and
 * its fields are disabled, so that what is shown stays what was asked with, and
 * `button` does nothing more. It says so and is not
 * disabled, which would take the keyboard's focus from it. A request past
 * its time takes no answer, so its button goes; where the button is not on
 * screen any more, the focus goes to what is said. Where the server said to
 * wait, `holds()`, the buttons that would ask it again, are held until then.
 */
export async function attempt(doc, button, errorId, action, holds = () => [button]) {
  if (stillWaits(doc, button, errorId) || button.getAttribute("aria-disabled") === "true") return
  const others = [...doc.querySelectorAll("main :is(button, input, select, textarea)")].filter((other) => other !== button && !other.disabled)
  for (const other of others) other.disabled = true
  button.setAttribute("aria-disabled", "true")
  say(doc, errorId, "")
  try {
    await action()
  } catch (error) {
    tell(doc, errorId, error)
    if (error.detail?.request) button.hidden = true
    if (button.offsetParent === null) focusOn($(doc, errorId))
    holdFor(doc, holds(), errorId, error)
  } finally {
    if (!waiting.has(button)) button.removeAttribute("aria-disabled")
    for (const other of others) other.disabled = false
  }
}

/**
 * Show the ways on of a page that a person comes to with an @name or without
 * one (`ways`): both, each under its title, where the page can be gone on from
 * with one `forNew`, and else the first alone, which is then the page's own.
 */
export function showWays(doc, forNew) {
  for (const id of ["new-way", "have-title"]) $(doc, id).hidden = !forNew
}

/** `error` as such a page says it: whoever has no @name may ask for a passkey first, and is told what comes before it while that way is shown. */
export const saidOnWays = (doc, error) => (error.reason === "none_picked" && !$(doc, "new-way").hidden ? new Refusal("none_yet") : error)

/** Take the keyboard's focus to `element`, which is only read. */
export function focusOn(element) {
  element.tabIndex = -1
  element.focus()
}

/**
 * A key's row (`listing`), named by its kid: its label and a Remove button
 * that asks first, then calls `remove(button)` from its own Remove; the
 * passkey in use gets no button. Each button says to who hears it alone which
 * key it is for, and the keyboard's focus goes to the question, which is only
 * read, and with Keep back to the button that asked. `says` has the button's word and the question
 * for a key of another kind.
 */
export function keyRow(doc, {kid, label, current}, remove, says = {press: "Remove", question: `Remove ${label}? It stops working at every CYFR, usually within five minutes. So does every browser it signed in and every device it let in. In a browser of your own, sign in again. On a device of your own, confirm with a passkey again in the CYFR app.`}) {
  const made = (word, press) => {
    const button = doc.createElement("button")
    button.type = "button"
    button.textContent = word
    button.setAttribute("aria-label", `${word} ${label}`)
    button.addEventListener("click", press)
    return button
  }
  const row = doc.createElement("li")
  row.setAttribute("data-kid", kid)
  const text = doc.createElement("span")
  text.textContent = label
  row.append(text)
  if (current) return row
  const ask = made(says.press, () => {
    const question = doc.createElement("span")
    question.textContent = says.question
    const yes = made(says.press, () => remove(yes))
    yes.className = "danger"
    const keep = made("Keep", () => {
      row.replaceChildren(text, ask)
      ask.focus()
    })
    row.replaceChildren(text, question, yes, keep)
    focusOn(question)
  })
  row.append(ask)
  return row
}

/**
 * Draw `rows` as the list of keys. Where the keyboard's focus was in a row, it
 * goes to the one in that row's place, or to the words that there is none,
 * which the page shows before, or to the list where it has none.
 */
export function showRows(doc, rows) {
  const list = $(doc, "keys")
  const at = [...list.children].findIndex((row) => row.contains(doc.activeElement))
  list.replaceChildren(...rows)
  if (at >= 0) focusOn(rows[Math.min(at, rows.length - 1)] ?? $(doc, "no-keys") ?? list)
}

/**
 * A fact's label and its lines, as `named` reads them: text, never markup,
 * each line isolated so no character of one reorders another or its label.
 */
export function factRow(doc, [label, lines]) {
  const term = doc.createElement("dt")
  term.textContent = label
  const value = doc.createElement("dd")
  value.append(
    ...lines.map((line) => {
      const text = doc.createElement("bdi")
      text.textContent = line
      return text
    })
  )
  return [term, value]
}

/** The recovery code drawn into `slot`, a line break allowed only after each group's hyphen. */
export function drawCode(doc, slot, code) {
  const groups = code.split("-")
  slot.replaceChildren(
    ...groups.flatMap((group, i) => (i < groups.length - 1 ? [doc.createTextNode(`${group}-`), doc.createElement("wbr")] : [doc.createTextNode(group)]))
  )
}

// What each button copies that is on the page.
const copies = new Map()

/**
 * Have `button` copy `code`, or nothing. It says "Copied" while that is what was
 * written to the clipboard last. A write may end long after its press, when the
 * button is for another code already: the clipboard has the old one then, and
 * the button says so of none. A refused write leaves it as it was.
 */
export function copiesCode(button, code, clipboard = globalThis.navigator?.clipboard) {
  button.textContent = "Copy"
  button.onclick = null
  copies.delete(button)
  if (code === undefined) return
  copies.set(button, code)
  button.onclick = async () => {
    try {
      await clipboard.writeText(code)
    } catch (_error) {
      // The code stays on screen to copy by hand or print.
      return
    }
    for (const [one, its] of copies) one.textContent = its === code ? "Copied" : "Copy"
  }
}
