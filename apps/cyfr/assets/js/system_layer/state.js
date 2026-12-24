// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

/**
 * The system layer's show and hide, as a state machine with no DOM access.
 * The hook feeds it events and performs the effects it answers, in order.
 *
 * Phases: `hidden`, `opening` (fullscreen and pointer lock are being left)
 * and `shown`. A prompt is never shown before the fullscreen exit it asked
 * for has settled: `ready` for the attempt in flight is the only way from
 * `opening` to `shown`.
 *
 * Every prompt is modal: everything else inert, focus trapped in it.
 *
 * A prompt's buttons hold as it is drawn: from its `show`, from the
 * moment the next prompt in the queue takes its place, and from the moment
 * what the shown prompt offers to press changes (`acts`, a name the server
 * gives it: its footer's two buttons and a question's choices), they take
 * no press until `HOLD_MS` have passed with none. A press within the hold is ignored
 * and starts it again, so the second click of a double click, or the next
 * of many fast ones, meant for whatever raised the prompt, decides nothing.
 * The hold counts from the drawing, never from what raised the prompt.
 * `heldAt` is the hold's start, or null when the buttons take presses.
 *
 * Every event carries `at`, the hook's monotonic clock in milliseconds.
 *
 * Events:
 *   {type: "sync", open, promptId, acts}         what the server renders now
 *   {type: "ready", attempt}                     the fullscreen exit settled
 *   {type: "cancel"}                             Escape, or the dialog's cancel:
 *                                                the server says what it does
 *   {type: "closed"}                             the dialog closed on its own
 *   {type: "escalated"}                          fullscreen or pointer lock was
 *                                                entered while shown
 *   {type: "press"}                              a pointer, key or click on
 *                                                the prompt
 *   {type: "lapse"}                              the hold's timer
 *
 * Effects (strings the hook performs; `close` closes whatever shows):
 *   remember-focus, exit-pointer-lock, exit-fullscreen, show, focus-first,
 *   close, restore-focus, push-escape, hold (the buttons drawn held, and
 *   the hold's end timed from `heldAt`), release (the buttons take presses)
 *
 * A press answered with `hold` was made while the buttons held: the hook
 * drops a click it carried.
 */

export const HOLD_MS = 500

export const initial = Object.freeze({
  phase: "hidden",
  promptId: null,
  acts: null,
  attempt: 0,
  heldAt: null
})

/** Whether a prompt's buttons in `state` still hold at `at`. */
export const holds = (state, at) => state.heldAt !== null && at - state.heldAt < HOLD_MS

const leave = ["exit-pointer-lock", "exit-fullscreen"]

export function transition(state, event) {
  switch (event.type) {
    case "sync":
      return sync(state, event)

    case "ready":
      if (state.phase === "opening" && event.attempt === state.attempt) {
        return {state: {...state, phase: "shown", heldAt: event.at}, effects: ["show", "focus-first", "hold"]}
      }
      return {state, effects: []}

    case "press":
      if (state.phase === "shown" && holds(state, event.at)) {
        return {state: {...state, heldAt: event.at}, effects: ["hold"]}
      }
      return {state, effects: []}

    case "lapse":
      if (state.heldAt === null) return {state, effects: []}
      // A timer that fired early times the rest of the hold.
      if (holds(state, event.at)) return {state, effects: ["hold"]}
      return {state: {...state, heldAt: null}, effects: ["release"]}

    case "cancel":
      // Only the server closes a prompt, and only one nothing waits on.
      return {state, effects: state.phase === "shown" ? ["push-escape"] : []}

    case "closed":
      // Only the server closes a prompt: one the browser closed while it is
      // still open is shown again, after leaving fullscreen again.
      if (state.phase === "shown") return reopen(state)
      return {state, effects: []}

    case "escalated":
      // A frame that took fullscreen or pointer lock while a prompt shows
      // could cover it; leave both and show the prompt above them again.
      if (state.phase === "shown") return reopen(state, ["close"])
      return {state, effects: []}

    default:
      return {state, effects: []}
  }
}

function sync(state, {open, promptId, acts = null, at}) {
  if (!open) {
    switch (state.phase) {
      case "shown":
        return {state: {...initial, attempt: state.attempt}, effects: ["close", "restore-focus"]}
      case "opening":
        return {state: {...initial, attempt: state.attempt}, effects: ["restore-focus"]}
      default:
        return {state, effects: []}
    }
  }

  switch (state.phase) {
    case "hidden": {
      const attempt = state.attempt + 1
      return {
        state: {phase: "opening", promptId, acts, attempt, heldAt: null},
        effects: ["remember-focus", ...leave]
      }
    }

    case "opening":
      return {state: {...state, promptId, acts}, effects: []}

    default:
      if (promptId === state.promptId) {
        if (acts === state.acts) return {state, effects: []}
        // What the shown prompt offers to press changed under the
        // pointer: its buttons hold as if it had just been drawn.
        return {state: {...state, acts, heldAt: at}, effects: ["hold"]}
      }
      // The next prompt in the queue: focus moves into it (`firstFocus`),
      // and its buttons hold as if it had just been drawn.
      return {state: {...state, promptId, acts, heldAt: at}, effects: ["focus-first", "hold"]}
  }
}

function reopen(state, first = []) {
  const attempt = state.attempt + 1
  return {state: {...state, phase: "opening", attempt}, effects: [...first, ...leave]}
}
