// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The pages' few DOM helpers and the one place their words for a refusal
// live. A page's HTML holds every section it can show; the script shows
// one at a time and fills in text, never HTML.

import {Refusal} from "./encoding.js"
import {Unreachable} from "./network.js"

const WORDS = {
  unreachable: "CYFR could not be reached. Check your connection and try again.",
  expired: "This request has expired. Go back to your CYFR and start again.",
  too_large: "This link is not one this page can answer.",
  invalid_fragment: "This link is not one this page can answer.",
  bad_link: "This link is not one this page can answer.",
  bad_config: "This page is not set up correctly. Try again later.",
  gone: "This account no longer exists.",
  not_found: "This account is not known here.",
  no_account: "That passkey does not belong to an account here.",
  unknown_passkey: "That passkey is no longer on its account. Use another passkey, or your recovery code.",
  not_proven: "That passkey could not be checked. Try again.",
  no_passkey: "This account has no passkey. Add one with your recovery code first.",
  name_taken: "That name is taken. Choose another.",
  name_invalid: "A name is 1 to 39 lowercase letters, digits and single hyphens, starting and ending with a letter or digit.",
  policy_changed: "The terms changed. Accept the new terms to finish.",
  name_unknown: "No one has that @name yet. Check what you typed.",
  not_a_code: "That is not a recovery code. Check what you typed.",
  typo: "That recovery code has a typo. Check each group and try again.",
  code_replaced: "That recovery code no longer works for its account.",
  other_code: "That recovery code is for another account.",
  stale_head: "Your account changed while this page was open. Start again.",
  duplicate_key: "That is already on your account.",
  cancelled: "The passkey was not used. Try again when you are ready.",
  made_not_added:
    "A new passkey was made on your device but was not added to your account, so it signs in nowhere. Press Add a passkey to try again, or delete that passkey from your device.",
  already_held: "This device or password manager already holds a passkey for this account. Make the new passkey on another one.",
  timed_out: "Your browser did not answer within two minutes, so this page stopped waiting. Try again.",
  no_public_key: "This browser made a passkey but did not hand over its key. Use Safari, Chrome or Firefox.",
  rate_limited: "Too many requests from your network just now. Wait a minute and try again."
}

/** The plain words for what went wrong. */
export function words(error) {
  if (error instanceof Unreachable) return WORDS.unreachable
  if (error instanceof Refusal) return WORDS[error.reason] ?? "Something went wrong. Try again."
  if (refusedPasskey(error)) return WORDS.cancelled
  if (error?.name === "InvalidStateError") return WORDS.already_held
  return "Something went wrong. Try again."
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
 * Say what went wrong in the element `id`. A CYFR's sign-in request past
 * its time, which the error then carries, also shows `start-again`, the
 * way to start the sign-in again at the CYFR that sent it, which it names.
 */
export function tell(doc, id, error) {
  say(doc, id, words(error))
  const request = error.detail?.request
  if (request?.purpose !== "sign_in") return
  const again = $(doc, "start-again")
  again.textContent = `Start again at ${cyfrAt(request.audience)}`
  again.setAttribute("href", request.return)
  again.hidden = false
}

/**
 * A passkey the browser refused: the person cancelled, or this browser
 * holds no passkey the page may use, which the page cannot tell apart.
 */
const refusedPasskey = (error) => error?.name === "NotAllowedError" || error?.name === "AbortError"

/**
 * Run `action` with `button` disabled, showing what went wrong in the
 * element `errorId`; a page with an element `ways` shows it, the ways on,
 * from the first refused passkey. A request past its time takes no answer,
 * so its button goes.
 */
export async function attempt(doc, button, errorId, action) {
  button.disabled = true
  say(doc, errorId, "")
  try {
    await action()
  } catch (error) {
    tell(doc, errorId, error)
    button.hidden = Boolean(error.detail?.request)
    const ways = $(doc, "ways")
    if (ways && refusedPasskey(error)) ways.hidden = false
  } finally {
    button.disabled = false
  }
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
