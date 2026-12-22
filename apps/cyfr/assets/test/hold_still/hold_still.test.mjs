// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, test} from "node:test"

import HoldStill from "../../js/hooks/hold_still.js"

// Settings' scroller laid out as a column: each element stands at `y` in the
// content, `h` tall, so a change above an element moves it; the scroller
// shows 600 px from its scrollTop, clamped as a browser clamps it. A patch
// is a function that changes the layout, and the records it made.
function page({top = 0} = {}) {
  let observed = null
  globalThis.MutationObserver = class {
    constructor(callback) {
      observed = callback
    }
    observe() {}
    disconnect() {
      observed = null
    }
  }
  globalThis.requestAnimationFrame = (run) => {
    frames.push(run)
    return frames.length
  }
  globalThis.cancelAnimationFrame = () => {}
  const frames = []
  const doc = {activeElement: null, body: {name: "body"}}
  const el = new EventTarget()
  const rows = []
  const box = (y, h) => ({top: y, bottom: y + h})
  const node = (name, h, more = {}) => {
    const n = {
      name,
      h,
      isConnected: true,
      hidden: false,
      closest: () => null,
      matches: (selector) => (more.field ? selector.includes("select") : selector === ":focus-visible" && n.visible),
      getClientRects: () => (n.hidden ? [] : [box(0, n.h)]),
      focus: () => {
        doc.activeElement = n
        const event = new Event("focusin")
        Object.defineProperty(event, "target", {value: n})
        el.dispatchEvent(event)
      },
      getBoundingClientRect: () => box(offset(n) - el.scrollTop, n.h),
      ...more
    }
    rows.push(n)
    return n
  }
  const offset = (n) => rows.slice(0, rows.indexOf(n)).reduce((sum, r) => sum + (r.hidden ? 0 : r.h), 0)
  const height = () => rows.reduce((sum, r) => sum + (r.hidden ? 0 : r.h), 0)
  let scroll = top
  const clamp = (value) => Math.max(0, Math.min(value, height() - 600))
  Object.defineProperty(el, "scrollTop", {
    get: () => (scroll = clamp(scroll)),
    set: (value) => {
      scroll = clamp(value)
    }
  })
  Object.defineProperty(el, "scrollHeight", {get: height})
  Object.assign(el, {
    clientHeight: 600,
    ownerDocument: doc,
    contains: (n) => rows.includes(n),
    getBoundingClientRect: () => box(0, 600)
  })
  doc.elementFromPoint = (_x, y) => rows.find((r) => !r.hidden && offset(r) - scroll <= y && y < offset(r) - scroll + r.h)

  const step = node("step 1", 60)
  const reason = node("reason", 64)
  const gap = node("gap", 300)
  const model = node("model", 40, {field: true})
  const below = node("below", 40)
  node("tail", 2000)
  el.scrollTop = top

  const hook = Object.assign(Object.create(HoldStill), {el})
  hook.mounted()
  const send = (type, props = {}) => {
    const event = new Event(type)
    Object.assign(event, props)
    el.dispatchEvent(event)
  }
  const frame = () => frames.splice(0).forEach((run) => run())
  return {
    el,
    doc,
    hook,
    rows: {step, reason, gap, model, below},
    node,
    // Where `n` stands on the screen.
    at: (n) => n.getBoundingClientRect().top,
    point(n) {
      send("pointermove", {clientX: 5, clientY: this.at(n) + 1})
      frame()
    },
    focus(n) {
      doc.activeElement = n
      const event = new Event("focusin")
      Object.defineProperty(event, "target", {value: n})
      el.dispatchEvent(event)
    },
    scroll(to) {
      el.scrollTop = to
      send("scroll")
    },
    patch(change, records = [{type: "childList"}]) {
      change()
      observed?.(records)
    },
    send,
    frame
  }
}

afterEach(() => {
  delete globalThis.MutationObserver
  delete globalThis.requestAnimationFrame
  delete globalThis.cancelAnimationFrame
})

test("at the page's top a row that grows above what is pointed at moves the scroll, not it", () => {
  const p = page()
  p.point(p.rows.model)
  const was = p.at(p.rows.model)
  p.patch(() => (p.rows.reason.h = 128))
  assert.equal(p.at(p.rows.model), was)
  assert.equal(p.el.scrollTop, 64)
})

test("a change in view above what is pointed at, which the browser leaves, is held", () => {
  const p = page({top: 64})
  p.point(p.rows.model)
  const was = p.at(p.rows.model)
  p.patch(() => (p.rows.reason.h = 0))
  assert.equal(p.at(p.rows.model), was)
  p.patch(() => (p.rows.reason.h = 64))
  assert.equal(p.at(p.rows.model), was)
})

test("a change wholly above the screen is answered once", () => {
  const p = page({top: 150})
  p.point(p.rows.model)
  p.patch(() => (p.rows.reason.h = 0))
  assert.equal(p.el.scrollTop, 86)
})

test("at the page's top a shrink above cannot be given way to, and nothing else moves", () => {
  const p = page()
  p.point(p.rows.model)
  p.patch(() => (p.rows.reason.h = 0))
  assert.equal(p.el.scrollTop, 0)
  // The place it now stands is the one held from here.
  p.patch(() => (p.rows.reason.h = 64))
  assert.equal(p.el.scrollTop, 64)
})

test("a patch in the frame after the pointer moved holds the control it moved to", () => {
  const p = page({top: 64})
  p.point(p.rows.step)
  // Onto Model, and a patch before the next frame.
  p.send("pointermove", {clientX: 5, clientY: p.at(p.rows.model) + 1})
  const was = p.at(p.rows.model)
  p.patch(() => (p.rows.reason.h = 0))
  assert.equal(p.at(p.rows.model), was)
})

test("a change below what is pointed at moves nothing", () => {
  const p = page({top: 64})
  p.point(p.rows.model)
  p.patch(() => (p.rows.below.h = 200))
  assert.equal(p.el.scrollTop, 64)
})

test("the focused field is held, wherever the pointer is", () => {
  const p = page({top: 64})
  p.focus(p.rows.model)
  p.point(p.rows.below)
  const was = p.at(p.rows.model)
  p.patch(() => (p.rows.reason.h = 0))
  assert.equal(p.at(p.rows.model), was)
})

test("a control the keyboard focused is held over what the pointer rests on", () => {
  const p = page({top: 64})
  p.rows.below.visible = true
  p.point(p.rows.model)
  p.focus(p.rows.below)
  const was = p.at(p.rows.below)
  p.patch(() => (p.rows.reason.h = 0))
  assert.equal(p.at(p.rows.below), was)
})

test("the person's own change is never fought: their press's task and LiveView's reply to it", () => {
  const p = page({top: 64})
  p.point(p.rows.model)
  p.send("click")
  p.patch(() => (p.rows.reason.h = 0))
  assert.equal(p.el.scrollTop, 64)

  const q = page({top: 64})
  q.point(q.rows.model)
  const button = {getAttribute: () => "button"}
  q.patch(() => (q.rows.reason.h = 0), [
    {type: "attributes", attributeName: "class", oldValue: "button phx-click-loading", target: button}
  ])
  assert.equal(q.el.scrollTop, 64)
})

test("near the bottom a shrink above, which the browser clamps, is held all the same", () => {
  // The newcomer's case: the page 170 px from its end, 180 px going above.
  const p = page()
  p.scroll(p.el.scrollHeight - 600 - 170)
  p.point(p.rows.model)
  const was = p.at(p.rows.model)
  p.patch(() => (p.rows.gap.h = 120))
  assert.equal(p.at(p.rows.model), was)
})

test("the page's own scroll in the task of a patch is where it meant to stand, and is kept", () => {
  const p = page({top: 64})
  p.point(p.rows.model)
  p.patch(() => {
    p.rows.reason.h = 0
    p.el.scrollTop = 300
  })
  assert.equal(p.el.scrollTop, 300)
})

test("with nothing of theirs, what stands at the top edge is held, as the browser held it", () => {
  const p = page({top: 150})
  p.hook.mark()
  assert.equal(p.hook.held.el, p.rows.gap)
  p.patch(() => (p.rows.reason.h = 0))
  assert.equal(p.el.scrollTop, 86)
})

test("at the page's top with nothing of theirs, nothing is held", () => {
  const p = page()
  p.rows.step.closest = () => null
  p.doc.elementFromPoint = () => p.el
  p.hook.mark()
  assert.equal(p.hook.held, null)
})

test("their own scroll is not a move, and a change after it holds from where they left it", () => {
  const p = page({top: 64})
  p.point(p.rows.model)
  p.scroll(120)
  p.patch(() => (p.rows.reason.h = 0))
  assert.equal(p.el.scrollTop, 56)
})

test("what is held and goes, or is hidden, moves nothing", () => {
  const p = page({top: 64})
  p.point(p.rows.model)
  p.rows.model.isConnected = false
  p.patch(() => (p.rows.reason.h = 0))
  assert.equal(p.el.scrollTop, 64)

  const q = page({top: 64})
  q.point(q.rows.model)
  q.patch(() => {
    q.rows.model.hidden = true
    q.rows.reason.h = 0
  })
  assert.equal(q.el.scrollTop, 64)
})

test("one in a window over the page is not held: the scroll cannot move it", () => {
  const p = page({top: 64})
  p.rows.model.closest = (selector) => (selector === "dialog[open]" ? {} : null)
  p.focus(p.rows.model)
  p.patch(() => (p.rows.reason.h = 0))
  assert.equal(p.el.scrollTop, 64)
})

test("a terminal typed in is held itself, not the field xterm moves with its program's cursor", () => {
  const p = page()
  const terminal = p.node("terminal", 400)
  const inTerminal = {field: true, closest: (selector) => (selector === ".xterm" ? terminal : null)}
  const above = p.node("rows above the cursor", 0)
  p.focus(p.node("xterm's field", 20, inTerminal))
  p.patch(() => (above.h = 300))
  assert.equal(p.el.scrollTop, 0)
  const was = p.at(terminal)
  p.patch(() => (p.rows.reason.h = 128))
  assert.equal(p.at(terminal), was)
})

test("once gone, the page hears nothing", () => {
  const p = page({top: 64})
  p.point(p.rows.model)
  p.hook.destroyed()
  p.patch(() => (p.rows.reason.h = 0))
  assert.equal(p.el.scrollTop, 64)
})

test("a focused control a change closes keeps its place, and has the focus back when it opens", () => {
  const p = page({top: 64})
  p.focus(p.rows.model)
  const was = p.at(p.rows.model)
  // Closed while its program is asked: the browser lets the focus fall to the page.
  p.patch(() => {
    p.rows.model.disabled = true
    p.doc.activeElement = p.doc.body
    p.rows.reason.h = 0
  })
  assert.equal(p.at(p.rows.model), was)
  p.frame()
  p.patch(() => (p.rows.reason.h = 64))
  assert.equal(p.at(p.rows.model), was)
  p.patch(() => (p.rows.model.disabled = false))
  assert.equal(p.doc.activeElement, p.rows.model)
})

test("a focus LiveView gives back to the held field in its patch does not hide the patch's move", () => {
  const p = page({top: 64})
  p.focus(p.rows.model)
  const was = p.at(p.rows.model)
  p.patch(() => {
    p.rows.reason.h = 0
    // LiveView's restoreFocus, inside the same patch, before the observer hears it.
    p.rows.model.focus()
  })
  assert.equal(p.at(p.rows.model), was)
})

test("a focus the person moved meanwhile is theirs, and is not taken back", () => {
  const p = page({top: 64})
  p.focus(p.rows.model)
  p.patch(() => {
    p.rows.model.disabled = true
    p.doc.activeElement = p.doc.body
  })
  p.send("keydown")
  p.focus(p.rows.below)
  p.patch(() => (p.rows.model.disabled = false))
  assert.equal(p.doc.activeElement, p.rows.below)
})

test("it keeps no value and no text: what it holds is an element, two numbers and a flag", () => {
  const p = page({top: 64})
  p.focus(p.rows.model)
  assert.deepEqual(Object.keys(p.hook.held).sort(), ["el", "focused", "scroll", "top"])
  assert.equal(typeof p.hook.held.top, "number")
  assert.equal(typeof p.hook.held.scroll, "number")
  assert.equal(p.hook.held.focused, true)
})
