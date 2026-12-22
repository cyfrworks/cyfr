// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The one clipboard copy, for the window's "phx:clipboard" event. Both
// producer paths land there: JS.dispatch("phx:clipboard", ...) fires it on
// the element pressed, and push_event("clipboard", ...) from a LiveView
// arrives as the same event on the window.
//
// A Copy button (`[data-copy]`, PrismWeb.CoreComponents.copy_button/1)
// answers where it was pressed: its words read "Copied" for a moment, or
// "Could not copy" when the browser refuses the write or has no clipboard
// to write to, and then what they read before. A reader hears the same in
// the button's own status element. Any other element that copies is left
// as it is drawn.

export const SAID_MS = 2000
export const COPIED = "Copied"
export const REFUSED = "Could not copy"
const COPY = {done: COPIED, refused: REFUSED}
// What a button that saves a picture rather than copying it answers: the
// page hands the browser the file and never learns whether it was kept.
export const SAVE = {done: "Download started", refused: "Could not save"}

// The words a button read before its answer, and the timer that puts them
// back, by button.
const held = new WeakMap()

function button(target) {
  return target && typeof target.closest === "function" ? target.closest("[data-copy]") : null
}

function say(el, state, answers, env) {
  if (!el) return state
  const label = el.querySelector("[data-copy-label]")
  const said = el.querySelector("[data-copy-said]")
  const before = held.get(el)
  if (before) env.clearTimeout(before.timer)
  const words = before ? before.words : label ? label.textContent : ""
  const now = state === "copied" ? answers.done : answers.refused
  if (label) label.textContent = now
  if (said) said.textContent = now
  el.setAttribute("data-copied", state)
  const timer = env.setTimeout(() => {
    held.delete(el)
    if (label) label.textContent = words
    if (said) said.textContent = ""
    el.removeAttribute("data-copied")
  }, SAID_MS)
  held.set(el, {words, timer})
  return state
}

// Copies the event's text, and answers on the Copy button it came from.
// Resolves "copied" or "refused", or null when the event names no text.
export function copy(event, env = globalThis) {
  const text = event.detail && event.detail.text
  if (!text) return Promise.resolve(null)
  return answer(event.target, () => env.navigator.clipboard.writeText(text), COPY, env)
}

// Makes the write now, inside the press, and answers how it ends, in the
// words of `answers`, on the button `target` is in: "copied" or "refused",
// as `copy` resolves.
export function answer(target, write, answers = COPY, env = globalThis) {
  const el = button(target)
  let wrote
  try {
    wrote = write()
  } catch (error) {
    wrote = Promise.reject(error)
  }
  return Promise.resolve(wrote).then(
    () => say(el, "copied", answers, env),
    () => say(el, "refused", answers, env)
  )
}
