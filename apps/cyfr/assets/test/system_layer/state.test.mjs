// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {describe, test} from "node:test"

import {nextStop, tabOrder} from "../../js/system_layer/focus.js"
import {initial, transition} from "../../js/system_layer/state.js"

// Feed events in order; answer the final state and every effect, in order.
function run(events, state = initial) {
  const effects = []
  for (const event of events) {
    const next = transition(state, event)
    state = next.state
    effects.push(...next.effects)
  }
  return {state, effects}
}

const open = (promptId) => ({type: "sync", open: true, promptId})
const closed = {type: "sync", open: false, promptId: null}

describe("the tab order", () => {
  test("positive tabindex first, ascending, then tabindex 0 in document order", () => {
    const order = tabOrder([
      {tabIndex: 0},
      {tabIndex: 2},
      {tabIndex: 0},
      {tabIndex: 1},
      {tabIndex: 2}
    ])
    assert.deepEqual(order, [3, 1, 4, 0, 2])
  })

  test("a negative tabindex, a disabled control and a hidden one are never reached", () => {
    const order = tabOrder([
      {tabIndex: -1},
      {tabIndex: 0, disabled: true},
      {tabIndex: 0, hidden: true},
      {tabIndex: 0}
    ])
    assert.deepEqual(order, [3])
  })

  test("Tab and Shift+Tab wrap at both ends", () => {
    assert.equal(nextStop(3, 0, false), 1)
    assert.equal(nextStop(3, 2, false), 0)
    assert.equal(nextStop(3, 0, true), 2)
    assert.equal(nextStop(3, 1, true), 0)
  })

  test("from outside the prompt focus enters it; an empty prompt has no stop", () => {
    assert.equal(nextStop(3, -1, false), 0)
    assert.equal(nextStop(3, -1, true), 2)
    assert.equal(nextStop(0, -1, false), -1)
  })
})

describe("show and hide", () => {
  test("opening leaves pointer lock and fullscreen, and shows nothing yet", () => {
    const {state, effects} = run([open("p1")])
    assert.equal(state.phase, "opening")
    assert.deepEqual(effects, ["remember-focus", "exit-pointer-lock", "exit-fullscreen"])
  })

  test("the prompt shows once the fullscreen exit it asked for settles", () => {
    const {state: opening} = run([open("p1")])
    const {state, effects} = run([{type: "ready", attempt: opening.attempt}], opening)
    assert.equal(state.phase, "shown")
    assert.deepEqual(effects, ["show", "focus-first", "hold"])
  })

  test("a settled exit for an earlier attempt shows nothing", () => {
    const {state: opening} = run([open("p1")])
    const {state, effects} = run([{type: "ready", attempt: opening.attempt - 1}], opening)
    assert.equal(state.phase, "opening")
    assert.deepEqual(effects, [])
  })

  test("closing closes the dialog and returns focus", () => {
    const {state: opening} = run([open("p1")])
    const {state, effects} = run([{type: "ready", attempt: opening.attempt}, closed], opening)
    assert.equal(state.phase, "hidden")
    assert.deepEqual(effects, ["show", "focus-first", "hold", "close", "restore-focus"])
  })

  test("a prompt cleared before it showed only returns focus", () => {
    const {state, effects} = run([open("p1"), closed])
    assert.equal(state.phase, "hidden")
    assert.deepEqual(effects, ["remember-focus", "exit-pointer-lock", "exit-fullscreen", "restore-focus"])
  })

  test("the next prompt in the queue takes focus without closing the dialog", () => {
    const {state: opening} = run([open("p1")])
    const {state: shown} = run([{type: "ready", attempt: opening.attempt}], opening)
    const {state, effects} = run([open("p2")], shown)
    assert.equal(state.phase, "shown")
    assert.equal(state.promptId, "p2")
    assert.deepEqual(effects, ["focus-first", "hold"])
  })

  test("the same prompt rendered again does nothing", () => {
    const {state: opening} = run([open("p1")])
    const {state: shown} = run([{type: "ready", attempt: opening.attempt}], opening)
    assert.deepEqual(run([open("p1")], shown).effects, [])
  })
})

describe("dismissal", () => {
  const shown = () => {
    const {state: opening} = run([open("p1")])
    return run([{type: "ready", attempt: opening.attempt}], opening).state
  }

  test("Escape is told to the server, which alone closes a prompt", () => {
    assert.deepEqual(run([{type: "cancel"}], shown()).effects, ["push-escape"])
  })

  test("a dialog the browser closed while it is open is shown again, after leaving fullscreen", () => {
    const {state, effects} = run([{type: "closed"}], shown())
    assert.equal(state.phase, "opening")
    assert.deepEqual(effects, ["exit-pointer-lock", "exit-fullscreen"])
  })

  test("fullscreen or pointer lock taken while a prompt shows is left, and the prompt shown above it", () => {
    const {state, effects} = run([{type: "escalated"}], shown())
    assert.equal(state.phase, "opening")
    assert.deepEqual(effects, ["close", "exit-pointer-lock", "exit-fullscreen"])
  })
})

describe("a prompt's buttons hold as it is drawn", () => {
  // A prompt drawn at `at` on the hook's clock.
  const drawnAt = (at, promptId = "p1") => {
    const {state: opening} = run([open(promptId)])
    return run([{type: "ready", attempt: opening.attempt, at}], opening).state
  }
  const press = (at) => ({type: "press", at})
  const lapse = (at) => ({type: "lapse", at})

  test("a press within 500 ms of the prompt's drawing is ignored and starts the hold again; one 500 ms after the last is taken", () => {
    const drawn = drawnAt(1000)
    assert.equal(drawn.heldAt, 1000)

    const first = transition(drawn, press(1080))
    assert.deepEqual(first.effects, ["hold"], "a double click's second press, 80 ms after the drawing")
    assert.equal(first.state.heldAt, 1080)

    const second = transition(first.state, press(1579))
    assert.deepEqual(second.effects, ["hold"], "499 ms after the last press, still held")
    assert.equal(second.state.heldAt, 1579)

    const taken = transition(second.state, press(2079))
    assert.deepEqual(taken.effects, [], "500 ms after the last press, taken")
    assert.equal(taken.state, second.state)
  })

  test("the next prompt in the queue holds from the moment it takes the last one's place", () => {
    const released = run([lapse(500)], drawnAt(0)).state
    assert.equal(released.heldAt, null)

    const {state: next, effects} = run([{...open("p2"), at: 5000}], released)
    assert.deepEqual(effects, ["focus-first", "hold"])
    assert.equal(next.heldAt, 5000)

    assert.deepEqual(transition(next, press(5300)).effects, ["hold"])
    assert.deepEqual(run([press(5300), press(5800)], next).effects, ["hold"], "the press 500 ms after the last is taken")
  })

  test("the hold's timer releases the buttons once 500 ms have passed with no press, and an early one times the rest", () => {
    const drawn = drawnAt(0)

    const early = transition(drawn, lapse(499))
    assert.deepEqual(early.effects, ["hold"])
    assert.equal(early.state.heldAt, 0)

    const {state, effects} = transition(early.state, lapse(500))
    assert.deepEqual(effects, ["release"])
    assert.equal(state.heldAt, null)
    assert.deepEqual(transition(state, press(501)).effects, [], "a released prompt takes every press")
    assert.deepEqual(transition(state, lapse(900)).effects, [], "a timer after the release does nothing")
  })

  test("a prompt shown again, after the browser closed it or a frame took fullscreen, holds again from its showing", () => {
    const released = run([lapse(500)], drawnAt(0)).state
    const {state: opening} = run([{type: "closed", at: 2000}], released)
    const {state, effects} = run([{type: "ready", attempt: opening.attempt, at: 2010}], opening)
    assert.deepEqual(effects, ["show", "focus-first", "hold"])
    assert.equal(state.heldAt, 2010)
  })

  test("what a shown prompt offers to press changing holds its buttons again, from the change", () => {
    const offered = {...open("p1"), acts: "Cancel||", at: 0}
    const {state: released} = run([offered, lapse(500)], drawnAt(0))
    assert.equal(released.heldAt, null)
    const {state, effects} = run([{...offered, acts: "Cancel|passkey|", at: 4000}], released)
    assert.deepEqual(effects, ["hold"])
    assert.equal(state.heldAt, 4000)
    assert.deepEqual(transition(state, press(4300)).effects, ["hold"], "the new act, pressed 300 ms after it was drawn")
    assert.deepEqual(run([{...offered, acts: "Cancel|passkey|", at: 5000}], state).effects, [], "the same acts drawn again")
  })

  test("no press is held while no prompt shows", () => {
    assert.deepEqual(transition(initial, press(0)).effects, [])
    const {state: opening} = run([open("p1")])
    assert.deepEqual(transition(opening, press(0)).effects, [])
    assert.equal(run([{...closed, at: 100}], drawnAt(0)).state.heldAt, null)
  })
})
