// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

import Door from "../../js/hooks/door.js"

const css = readFileSync(new URL("../../css/door.css", import.meta.url), "utf8")

// The door's popover as LiveView mounts it, with its search field.
function mount(value = "") {
  const listeners = {}
  const handlers = {}
  const pushed = []
  const field = {value, focused: 0, focus() { this.focused += 1 }}
  const el = {
    shown: 0,
    showPopover() { this.shown += 1 },
    querySelector: (selector) => (selector === "input" ? field : null),
    addEventListener: (type, fn) => (listeners[type] = fn),
    removeEventListener: (type) => delete listeners[type]
  }
  const hook = Object.create(Door)
  Object.assign(hook, {
    el,
    handleEvent: (name, fn) => (handlers[name] = fn),
    pushEvent: (name, payload) => pushed.push([name, payload])
  })
  hook.mounted()
  return {hook, el, field, listeners, handlers, pushed}
}

test("the palette's ask shows the door", () => {
  const {el, handlers} = mount()
  handlers.show_door()
  assert.equal(el.shown, 1)
})

test("an opened door has the keyboard in its search and tells the shell it is shown", () => {
  const {field, listeners, pushed} = mount()
  listeners.toggle({newState: "open"})
  assert.equal(field.focused, 1)
  assert.deepEqual(pushed, [["door_shown", {}]])
})

test("a name takes a second line before it is cut", () => {
  const name = css.match(/\.door-name \{([^}]*)\}/)[1]
  assert.match(name, /-webkit-line-clamp: 2;/)
  assert.match(name, /overflow-wrap: anywhere;/)
  assert.doesNotMatch(name, /white-space: nowrap/)
})

test("a closed door forgets what was typed, on the page and in the shell", () => {
  const {field, listeners, pushed} = mount("clo")
  listeners.toggle({newState: "closed"})
  assert.equal(field.value, "")
  assert.deepEqual(pushed, [["door_search", {query: ""}]])
})

test("a door closed with nothing typed tells the shell nothing", () => {
  const {listeners, pushed} = mount()
  listeners.toggle({newState: "closed"})
  assert.deepEqual(pushed, [])
})


test("on a phone the door takes the screen", () => {
  const phone = css.match(/@media \(width < 640px\) \{([\s\S]*)\}\s*$/)
  assert.ok(phone, "the phone's rules")
  assert.match(phone[1], /\.door \{[^}]*width: 100vw;[^}]*height: 100dvh;[^}]*border-radius: 0;/)
  assert.match(phone[1], /\.door ul \{ grid-template-columns: 1fr;[^}]*\}/)
})

// The door shows light or dark with the frame around it: its colours are
// the page's own roles, each a light and a dark value there, and it sets
// no scheme of its own, which would follow the system past the person's
// choice.
test("every colour of the door is one of the page's roles, or a light and a dark value, and it sets no scheme of its own", () => {
  const page = readFileSync(new URL("../../css/app.css", import.meta.url), "utf8")
  const roles = [...new Set([...css.matchAll(/var\((--color-[a-z-]+)\)/g)].map(([, role]) => role))]
  assert.ok(roles.length >= 6)
  for (const role of roles) assert.match(page, new RegExp(`${role}: light-dark\\(#[0-9a-f]{6}, #[0-9a-f]{6}\\);`), role)
  for (const [, name, value] of css.matchAll(/^\s*(--[a-z0-9-]+):\s*(.*);$/gm)) assert.match(value, /^light-dark\(.+, .+\)$/, name)
  const outside = css.replace(/^\s*--[a-z0-9-]+:.*;$/gm, "")
  assert.doesNotMatch(outside, /#[0-9a-f]{3,8}\b|rgb\(/i)
  assert.doesNotMatch(css.replace(/\/\*[\s\S]*?\*\//g, ""), /color-scheme/)
})

test("the door's text is the page's scale, its icon's emoji apart", () => {
  const sizes = [...css.matchAll(/([.\w-]+)[^{}]*\{[^}]*font-size: ([^;]+);/g)]
    .filter(([, selector]) => selector !== ".door-icon")
    .map(([, , size]) => size)
  assert.ok(sizes.length >= 4)
  for (const size of sizes) assert.match(size, /^var\(--text-(title|heading|read|note|label)\)$/)
})
