// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The pages' few DOM helpers and the one place their words for a refusal
// live. A page's HTML holds every section it can show; the script shows
// one at a time and fills in text, never HTML.

import {Refusal} from "./encoding.js"
import {Unreachable} from "./network.js"

const WORDS = {
  unreachable: "CYFR could not be reached. Check your connection and try again.",
  expired: "This request has expired. Start again at your CYFR.",
  too_large: "This link does not work here.",
  invalid_fragment: "This link does not work here.",
  bad_link: "This link does not work here.",
  bad_config: "This page is not set up correctly. Try again later.",
  gone: "This account no longer exists.",
  not_found: "This account is not known here.",
  no_account: "That passkey does not belong to an account here.",
  unknown_passkey: "That passkey was removed. Use another one, or your recovery code.",
  not_proven: "That passkey could not be checked. Try again.",
  no_passkey: "This account has no passkey. Add one with your recovery code first.",
  name_taken: "That name is taken. Choose another.",
  name_empty: "Type your @name.",
  name_invalid: "Use lowercase letters, digits and single hyphens, 39 at most.",
  policy_changed: "The terms changed. Accept them to finish.",
  code_empty: "Type your recovery code.",
  not_a_code: "That is not a recovery code. Check what you typed.",
  typo: "That recovery code has a typo. Check each group.",
  code_replaced: "That recovery code no longer works.",
  other_code: "That recovery code is for another account.",
  stale_head: "Your account changed meanwhile. Start again.",
  duplicate_key: "That is already on your account.",
  cancelled: "The passkey was not used. Try again.",
  made_not_added:
    "A new passkey was made on your device but was not added to your account, so it signs in nowhere. Press Add a passkey to try again, or delete that passkey from your device.",
  already_held: "This device or password manager already has your passkey. Make the new one on another.",
  timed_out: "That took too long. Try again.",
  no_public_key: "This browser's passkeys do not work here. Use Safari, Chrome or Firefox.",
  rate_limited: "Too many tries. Wait a minute and try again."
}

// A confirmation whose change cannot be shown whole: no title, or a record
// that is not the one signed or does not read (sign_in.js).
const UNSHOWN = "This page cannot show the whole change it is asked to sign, so nothing can be signed here. Ask for the change again at your CYFR."

/** The plain words for what went wrong. */
export function words(error) {
  if (error instanceof Unreachable) return WORDS.unreachable
  if (error instanceof Refusal && ["record", "title"].includes(error.detail.field)) return UNSHOWN
  if (error instanceof Refusal && error.reason === "rate_limited" && error.detail.wait) return `Too many tries. Try again in ${span(error.detail.wait)}.`
  if (error instanceof Refusal) return WORDS[error.reason] ?? "Something went wrong. Try again."
  if (refusedPasskey(error)) return WORDS.cancelled
  if (error?.name === "InvalidStateError") return WORDS.already_held
  return "Something went wrong. Try again."
}

/** `seconds` as a person is told them, never less: "12 seconds", "2 minutes", "3 hours". */
function span(seconds) {
  const [count, unit] = seconds <= 90 ? [seconds, "second"] : seconds <= 90 * 60 ? [Math.ceil(seconds / 60), "minute"] : [Math.ceil(seconds / 3600), "hour"]
  return `${count} ${unit}${count === 1 ? "" : "s"}`
}

export const $ = (doc, id) => doc.getElementById(id)

/** Show the section `id` of `doc` and hide its siblings in `main`. */
export function only(doc, id) {
  for (const section of doc.querySelectorAll("main > section")) section.hidden = section.id !== id
}

export function say(doc, id, text) {
  const element = $(doc, id)
  element.textContent = text
  element.hidden = text === ""
}

// A CYFR's private address (Prima's link names it), which its own computer
// alone reaches it at and no person ever typed.
const PRIVATE = /^http:\/\/h-[a-z2-7]{16}\.localhost(?::[0-9]+)?$/

/** What a person calls the CYFR at `audience`: its address, or "your CYFR" at a private one. */
export const cyfrAt = (audience) => (PRIVATE.test(audience) ? "your CYFR" : audience)

/**
 * Say what went wrong in the element `id`, with the way back to the CYFR of
 * a request past its time, which the error then carries.
 */
export function tell(doc, id, error) {
  say(doc, id, words(error))
  if (error.detail?.request) showWayBack(doc, error.detail.request)
}

/** Show `start-again`, the way back to the CYFR that sent `request`, which it names. */
export function showWayBack(doc, request) {
  const again = $(doc, "start-again")
  again.textContent = `${request.purpose === "sign_in" ? "Start again at" : "Go back to"} ${cyfrAt(request.audience)}`
  again.setAttribute("href", request.return)
  again.hidden = false
}

/**
 * A passkey the browser refused: the person cancelled, or this browser
 * holds no passkey the page may use, which the page cannot tell apart.
 */
const refusedPasskey = (error) => error?.name === "NotAllowedError" || error?.name === "AbortError"

/** Whether `button` does nothing when it is pressed: its action runs, or the server it asks said to wait. */
export const isHeld = (button) => button.getAttribute("aria-disabled") === "true"

/**
 * Hold `button` for as long as the server that refused with `error`, said in
 * the element `errorId`, said to wait, and then say there that the time is
 * over. Answers whether there is a wait.
 */
export function holdFor(doc, button, errorId, error) {
  const wait = error.detail?.wait
  if (!wait) return false
  const said = words(error)
  button.setAttribute("aria-disabled", "true")
  setTimeout(() => {
    button.removeAttribute("aria-disabled")
    if ($(doc, errorId).textContent === said) say(doc, errorId, "You can try again now.")
  }, wait * 1000)
  return true
}

/**
 * Run the `action` of `button`, showing what went wrong in the element
 * `errorId`. One runs at a time: until it is over the page's other buttons
 * are disabled, and `button` does nothing more. It says so and is not
 * disabled, which would take the keyboard's focus from it. A request past
 * its time takes no answer, so its button goes; where the button is not on
 * screen any more, the focus goes to what is said. One whose server said to
 * wait does nothing until then (`holdFor`).
 */
export async function attempt(doc, button, errorId, action) {
  if (isHeld(button)) return
  const others = [...doc.querySelectorAll("main button")].filter((other) => other !== button && !other.disabled)
  for (const other of others) other.disabled = true
  button.setAttribute("aria-disabled", "true")
  say(doc, errorId, "")
  let waits = false
  try {
    await action()
  } catch (error) {
    tell(doc, errorId, error)
    button.hidden = Boolean(error.detail?.request)
    if (button.offsetParent === null) focusOn($(doc, errorId))
    waits = holdFor(doc, button, errorId, error)
  } finally {
    if (!waits) button.removeAttribute("aria-disabled")
    for (const other of others) other.disabled = false
  }
}

/** Take the keyboard's focus to `element`, which is only read. */
export function focusOn(element) {
  element.tabIndex = -1
  element.focus()
}

/**
 * A key's row (`listing`), named by its kid: its label and a Remove button
 * that asks first, then calls `remove(button)` from its own Remove; the
 * passkey in use gets no button.
 */
export function keyRow(doc, {kid, label, current}, remove) {
  const row = doc.createElement("li")
  row.setAttribute("data-kid", kid)
  const text = doc.createElement("span")
  text.textContent = label
  row.append(text)
  if (current) return row
  const ask = doc.createElement("button")
  ask.type = "button"
  ask.textContent = "Remove"
  ask.addEventListener("click", () => {
    const question = doc.createElement("span")
    question.textContent = `Remove ${label}? It stops working at every CYFR.`
    const yes = doc.createElement("button")
    yes.type = "button"
    yes.className = "danger"
    yes.textContent = "Remove"
    yes.addEventListener("click", () => remove(yes))
    const keep = doc.createElement("button")
    keep.type = "button"
    keep.textContent = "Keep"
    keep.addEventListener("click", () => row.replaceChildren(text, ask))
    row.replaceChildren(text, question, yes, keep)
  })
  row.append(ask)
  return row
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

/** Write `code` to the clipboard and say so on `button`; a refused write leaves the button as it was. */
export async function copyCode(button, code, clipboard = globalThis.navigator?.clipboard) {
  try {
    await clipboard.writeText(code)
    button.textContent = "Copied"
  } catch (_error) {
    // The code stays on screen to copy by hand or print.
  }
}
