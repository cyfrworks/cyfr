// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The Aqua panel's hooks (PrismWeb.AquaPanelLive). The placement math is
// geometry.js's; these only wire the pointer, the keyboard and the window
// to it and draw the result.
//
// `AquaPanel`, on the panel (`#aqua-panel-sheet`), mounts each time the
// panel opens. It reads the kept placement the server renders (`data-x`,
// `data-y`, `data-w`, `data-h`), brings it inside the viewport and draws
// it through four CSS properties on the panel's own style (`--aqua-x`,
// `--aqua-y`, `--aqua-w`, `--aqua-h`), which aqua_panel.css places it by;
// the server leaves that attribute to the hook. On the desk the header
// drags it and the edges
// (`data-aqua-edge`) resize it, under pointer capture and behind a shield
// over the whole viewport (`data-aqua-moving` shows it), so no frame under
// the pointer takes the gesture; each settled gesture is sent as `place`,
// with the viewport it was made in (`vw`, `vh`).
// A gesture that does not settle (cancelled, its capture lost, the window
// losing focus or hidden, the socket gone) ends there: the shield goes and
// the panel stands where the last settled gesture left it. On the desk the
// area it may cover begins after the list of threads' column
// (`#aqua-panel-list`, at the screen's left edge), as the page's does. A
// release anywhere, outside the window included, settles it. In the hand
// it is a
// sheet whose handle (`data-aqua-handle`) pulls it to full height or down
// to close. Escape from inside closes it and gives focus back to its
// button, unless it is pressed in a dialog the panel holds.
//
// The thread's menu (`#aqua-panel-pane-menu`, the thread pane's, opened by
// the header's `data-aqua-menu-toggle`) is an element of the panel, under
// the command palette like the rest of it. The hook shows and hides it:
// the toggle, a press outside it, Escape inside it, the window losing
// focus, the palette opening and the server's `aqua:close_menu` (the
// thread shown was deleted and the panel lands elsewhere) close it; the
// panel closing removes it.
//
// `AquaPanelKeys`, on the panel's root, which is drawn open or closed,
// sends `toggle` on Ctrl+J while no modal prompt is open, and takes the
// server's `aqua:list`: in the hand it sends `back`, so the sheet shows
// the list; on the desk, where the list always stands, it puts the focus
// in the list's search. In the hand, while the open panel shows the list
// (the root's `data-showing`), the list is the sheet: it takes the focus
// when it comes in, from the way back, which goes with the sheet's
// header; and Escape from inside it closes the panel and gives the focus
// back to the button, as the list's × and the sheet's Escape do.
//
// `AquaFloat`, on the closed panel's floating lines (`#aqua-panel-afloat`,
// inert, so the page under it takes every press), mounts each time the
// panel closes. It stands the layer where geometry.js `afloat` says: on the
// desk where the panel opens, in the hand at the screen's foot above the
// shelf (`#canvas-shelf`). Each line the server puts (`[data-afloat-line]`)
// stays FLOAT_MS after its last change, which the hook hears as any change
// of the DOM inside it, then fades out and is taken away; with reduced
// motion asked for, it is taken away at once. The fade is an animation of
// its own, which changes no attribute, so it is never heard as a change.
// The text still being written (`[data-afloat-writing]`) stays as long as
// the server draws it. A line put has its times written in the reader's
// zone here (`localTimes`), so no line carries a hook of its own. A chat's
// line names its chat (`data-afloat-chat`): at each reading of the person's
// shared threads the server says which chats may float
// (`aqua:afloat_chats`), and every line of any other chat goes at once,
// without the fade. Destroyed, as a lost connection destroys it, the hook
// takes every line away with it: none stays with nothing left to fade it.

import {afloat, area, moved, opened, parseKept, postureFor, pulled, resized, settled, shown, sheet} from "./geometry.js"
import {localTimes} from "../system_layer/index.js"

const TOP_BAR = "topbar"
const BUTTON = "aqua-panel-button"
const PALETTE = "command-palette"
const LIST = "aqua-panel-list"
const SHELF = "canvas-shelf"
const LINE = "[data-afloat-line]"
const CHAT = "[data-afloat-chat]"

// How long a floating line stays after its last change, and how long it
// then takes to fade out.
export const FLOAT_MS = 8000
const FADE_MS = 600

// What a header press leaves alone: its own controls.
const CONTROL = "button, input, textarea, a, [data-aqua-edge]"

// A pointer that travels less than this is a click, not a pull.
const PULL_MIN_PX = 4

export const AquaPanel = {
  mounted() {
    this.level = "rest"
    this.gesture = null
    this.rect = opened(parseKept(this.el.dataset), buttonBox(), panelSpace())
    this.draw()

    this.onResize = () => this.draw()
    this.onDown = (event) => this.down(event)
    this.onMove = (event) => this.move(event)
    this.onUp = (event) => this.up(event)
    this.onLost = (event) => this.cancel(event)
    this.onClick = (event) => this.click(event)
    // Whether the person is using the panel: the pointer over it or the
    // focus inside it. Floating on the desk and not in use, it is drawn
    // see-through (`data-aqua-idle`).
    this.pointerIn = false
    this.focusIn = false
    this.onPointerIn = () => this.using({pointerIn: true})
    this.onPointerOut = () => this.using({pointerIn: false})
    this.onFocusIn = () => this.using({focusIn: true})
    this.onFocusOut = (event) =>
      this.using({focusIn: Boolean(event.relatedTarget && this.el.contains?.(event.relatedTarget))})
    this.onOutside = (event) => {
      if (!this.menuOpen() || !event.target || !event.target.closest) return
      if (!event.target.closest("#aqua-panel-pane-menu, [data-aqua-menu-toggle]")) this.closeMenu()
    }

    // Escape from anywhere inside, the thread's own view included, whose
    // keys no binding of the panel's view hears.
    this.onKey = (event) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) return
      // A dialog inside the panel (a picture opened large) keeps its own
      // Escape, and the panel stays open.
      const dialog = event.target?.closest?.('[role="dialog"]')
      if (dialog && dialog !== this.el) return
      event.preventDefault()
      // An open menu takes the Escape alone.
      if (this.menuOpen()) {
        this.closeMenu()
        return focusIn(this.el, "[data-aqua-menu-toggle]")
      }
      focusButton()
      this.pushEvent("close", {})
    }

    // The window losing focus, to a frame (whose presses the page never
    // hears) or to another window, ends a gesture and closes the menu; so
    // does the page being hidden.
    this.onBlur = () => this.interrupt()
    this.onVisibility = () => {
      if (document.visibilityState === "hidden") this.interrupt()
    }

    window.addEventListener("resize", this.onResize)
    window.addEventListener("blur", this.onBlur)
    window.addEventListener("pointerdown", this.onOutside, true)
    if (typeof document !== "undefined") document.addEventListener("visibilitychange", this.onVisibility)
    this.el.addEventListener("keydown", this.onKey)
    this.el.addEventListener("pointerdown", this.onDown)
    this.el.addEventListener("pointermove", this.onMove)
    this.el.addEventListener("pointerup", this.onUp)
    this.el.addEventListener("pointercancel", this.onLost)
    this.el.addEventListener("lostpointercapture", this.onLost)
    this.el.addEventListener("click", this.onClick)
    this.el.addEventListener("pointerenter", this.onPointerIn)
    this.el.addEventListener("pointerleave", this.onPointerOut)
    this.el.addEventListener("focusin", this.onFocusIn)
    this.el.addEventListener("focusout", this.onFocusOut)
    this.handleEvent("aqua:close_menu", () => this.closeMenu())
    this.watchPalette()
  },

  // The socket dropped: a gesture under way cannot be sent, so it ends.
  disconnected() {
    this.cancel()
  },

  destroyed() {
    this.cancel()
    window.removeEventListener("resize", this.onResize)
    window.removeEventListener("blur", this.onBlur)
    window.removeEventListener("pointerdown", this.onOutside, true)
    if (typeof document !== "undefined") document.removeEventListener("visibilitychange", this.onVisibility)
    if (this.palette) this.palette.disconnect()
  },

  interrupt() {
    this.cancel()
    this.closeMenu()
  },

  click(event) {
    const target = event.target
    if (!target || !target.closest) return
    if (target.closest("[data-aqua-menu-toggle]")) return this.menuOpen() ? this.closeMenu() : this.openMenu()
    if (!target.closest("[data-aqua-handle]")) return
    if (this.pulledLast) return (this.pulledLast = false)
    this.level = this.level === "full" ? "rest" : "full"
    this.draw()
  },

  menu() {
    return typeof this.el.querySelector === "function" ? this.el.querySelector("#aqua-panel-pane-menu") : null
  },

  menuOpen() {
    const menu = this.menu()
    return menu !== null && !menu.hidden
  },

  openMenu() {
    const menu = this.menu()
    if (!menu) return
    menu.hidden = false
    this.markToggle(true)
  },

  closeMenu() {
    const menu = this.menu()
    if (!menu || menu.hidden) return
    menu.hidden = true
    this.markToggle(false)
  },

  markToggle(open) {
    const toggle = this.el.querySelector("[data-aqua-menu-toggle]")
    if (toggle) toggle.setAttribute("aria-expanded", String(open))
  },

  // The command palette opening closes the menu, which it covers.
  watchPalette() {
    if (typeof document === "undefined" || typeof MutationObserver === "undefined") return
    const palette = document.getElementById(PALETTE)
    if (!palette) return
    this.palette = new MutationObserver(() => {
      if (palette.dataset.open === "true") this.closeMenu()
    })
    this.palette.observe(palette, {attributes: true, attributeFilter: ["data-open"]})
  },

  posture() {
    return postureFor(window.innerWidth)
  },

  draw(rect = null) {
    place(this.el, rect ?? shown({rect: this.rect, level: this.level}, this.posture(), panelSpace()))
    this.markIdle()
  },

  using(change) {
    Object.assign(this, change)
    this.markIdle()
  },

  // See-through on the desk while not in use; in the hand, always solid.
  markIdle() {
    const idle = this.posture() === "desk" && !this.pointerIn && !this.focusIn
    if (idle) this.el.dataset.aquaIdle = "true"
    else delete this.el.dataset.aquaIdle
  },

  down(event) {
    if (event.button !== 0 || this.gesture) return
    this.pulledLast = false
    const target = event.target
    if (!target.closest) return
    const hand = this.posture() === "hand"
    const edge = target.closest("[data-aqua-edge]")
    const handle = target.closest("[data-aqua-handle]")
    const grip = target.closest("[data-aqua-grip]")
    const space = panelSpace()
    let kind = null

    if (hand) {
      if (handle) kind = "pull"
    } else if (edge) {
      kind = "resize"
    } else if (grip && !target.closest(CONTROL)) {
      kind = "drag"
    }
    if (!kind) return

    event.preventDefault()
    const from = shown({rect: this.rect, level: this.level}, "desk", space)
    this.gesture = {kind, edge: edge && edge.dataset.aquaEdge, x: event.clientX, y: event.clientY, from, before: this.rect, space, id: event.pointerId}
    this.el.setPointerCapture(event.pointerId)
    // A release outside the panel, or outside the window, still settles it.
    window.addEventListener("pointerup", this.onUp)
    // The shield the stylesheet shows for this value covers every frame,
    // so the pointer's travel stays with the panel.
    this.el.dataset.aquaMoving = kind === "resize" ? `resize-${this.gesture.edge}` : kind
  },

  move(event) {
    const g = this.gesture
    if (!g || event.pointerId !== g.id) return
    const dx = event.clientX - g.x
    const dy = event.clientY - g.y

    if (g.kind === "pull") return this.draw(pulled(this.level, dy, g.space))
    this.rect = this.reshaped(g, dx, dy)
    this.draw()
  },

  up(event) {
    const g = this.end(event.pointerId)
    if (!g) return
    const dx = event.clientX - g.x
    const dy = event.clientY - g.y

    if (g.kind === "pull") {
      if (Math.abs(dy) < PULL_MIN_PX) return this.draw()
      this.pulledLast = true
      const level = settled(this.level, dy, g.space)
      if (level === "closed") {
        this.draw(sheet("rest", g.space))
        return this.pushEvent("close", {})
      }
      this.level = level
      return this.draw()
    }

    this.rect = this.reshaped(g, dx, dy)
    this.draw()
    // With the viewport it was made in, which the server holds it inside.
    if (!same(this.rect, g.from)) this.pushEvent("place", {...this.rect, ...viewport()})
  },

  // A gesture that does not settle: the panel goes back to where the last
  // settled one left it, and nothing is sent. With an event, only its own
  // pointer's.
  cancel(event = null) {
    const g = this.end(event ? event.pointerId : null)
    if (!g) return
    if (g.kind !== "pull") this.rect = g.before
    this.draw()
  },

  // The gesture of `pointerId` (any, when null) taken off: its shield, its
  // capture and its window listener go with it.
  end(pointerId) {
    const g = this.gesture
    if (!g || (pointerId !== null && pointerId !== g.id)) return null
    this.gesture = null
    delete this.el.dataset.aquaMoving
    window.removeEventListener("pointerup", this.onUp)
    if (typeof this.el.hasPointerCapture === "function" && this.el.hasPointerCapture(g.id)) {
      this.el.releasePointerCapture(g.id)
    }
    return g
  },

  reshaped(g, dx, dy) {
    if (g.kind === "drag") return moved(g.from, dx, dy, g.space)
    return resized(g.from, g.edge, dx, dy, g.space)
  }
}

export const AquaFloat = {
  mounted() {
    this.timers = new Map()
    this.onResize = () => this.draw()
    window.addEventListener("resize", this.onResize)
    this.watch = new MutationObserver((records) => {
      let put = false
      for (const record of records) put = this.changed(record) || put
      // The shelf and the button may have been drawn after the layer
      // mounted: a line put stands the layer again, before it is painted.
      if (put) this.draw()
    })
    this.watch.observe(this.el, {childList: true, subtree: true, characterData: true, attributes: true})
    this.handleEvent("aqua:afloat_chats", ({chats}) => this.keepChats(chats))
    this.draw()
    for (const line of this.el.querySelectorAll(LINE)) {
      localTimes(line)
      this.keep(line)
    }
  },

  destroyed() {
    window.removeEventListener("resize", this.onResize)
    this.watch.disconnect()
    for (const timer of this.timers.values()) clearTimeout(timer)
    this.timers.clear()
    for (const line of this.el.querySelectorAll(LINE)) line.remove()
  },

  draw() {
    const posture = postureFor(window.innerWidth)
    place(this.el, afloat(posture, parseKept(this.el.dataset), buttonBox(), panelSpace(), shelfTop()))
  },

  // A line put, or changed anywhere inside, stays FLOAT_MS more; a line put
  // has its times written in the reader's zone, which is a change inside it
  // and no line put. A line taken away changes only the list around it,
  // which is no line. Answers whether a line was put.
  changed(record) {
    const added = record.type === "childList" ? Array.from(record.addedNodes) : []
    for (const node of [record.target, ...added]) {
      const line = lineOf(node)
      if (line) this.keep(line)
    }
    const put = added.filter((node) => lineOf(node) === node)
    for (const line of put) localTimes(line)
    return put.length > 0
  },

  // The server's word: the chats whose lines may float. Every line of any
  // other chat goes now, its timer and any fade with it.
  keepChats(chats) {
    for (const line of this.el.querySelectorAll(CHAT)) {
      if (!chats.includes(line.dataset.afloatChat)) this.drop(line)
    }
  },

  drop(line) {
    clearTimeout(this.timers.get(line))
    this.timers.delete(line)
    if (typeof line.getAnimations === "function") for (const fading of line.getAnimations()) fading.cancel()
    line.remove()
  },

  keep(line) {
    clearTimeout(this.timers.get(line))
    if (typeof line.getAnimations === "function") for (const fading of line.getAnimations()) fading.cancel()
    this.timers.set(line, setTimeout(() => this.fade(line), FLOAT_MS))
  },

  fade(line) {
    this.timers.delete(line)
    if (reducedMotion() || typeof line.animate !== "function") return line.remove()
    line
      .animate([{opacity: 1}, {opacity: 0}], {duration: FADE_MS, easing: "ease-out", fill: "forwards"})
      .finished.then(
        () => line.remove(),
        () => {}
      )
  }
}

export const AquaPanelKeys = {
  mounted() {
    this.showing = this.el.dataset?.showing
    this.onKey = (event) => {
      if (this.listEscape(event)) {
        event.preventDefault()
        focusButton()
        return this.pushEvent("close", {})
      }
      if (!isToggle(event) || modalOpen()) return
      event.preventDefault()
      const sheet = this.el.querySelector("#aqua-panel-sheet")
      // Closing from inside the panel gives focus back to its button, as
      // Escape does; a close from the page leaves focus where it was.
      const active = typeof document !== "undefined" ? document.activeElement : null
      if ((sheet && sheet.contains(active)) || this.inListSheet(active)) focusButton()
      this.pushEvent("toggle", {})
    }
    window.addEventListener("keydown", this.onKey)
    this.handleEvent("aqua:list", () => {
      if (postureFor(window.innerWidth) === "hand") return this.pushEvent("back", {})
      const list = typeof document !== "undefined" && document.getElementById(LIST)
      if (list) focusIn(list, 'input[type="search"]')
    })
  },

  // The way back pressed in the hand hides itself with the sheet's
  // header; the list it brings in takes the focus.
  updated() {
    const showing = this.el.dataset?.showing
    if (showing !== this.showing && this.listIsSheet() && typeof document !== "undefined") {
      document.getElementById(LIST)?.focus()
    }
    this.showing = showing
  },

  destroyed() {
    window.removeEventListener("keydown", this.onKey)
  },

  // The open panel shows the list, in the hand, as its sheet.
  listIsSheet() {
    return (
      this.el.dataset?.showing === "list" &&
      postureFor(window.innerWidth) === "hand" &&
      this.el.querySelector("#aqua-panel-sheet") !== null
    )
  },

  inListSheet(target) {
    return Boolean(target?.closest?.(`#${LIST}`)) && this.listIsSheet()
  },

  // Escape from inside the list while it is the sheet, unless something
  // inside took it.
  listEscape(event) {
    return event.key === "Escape" && !event.defaultPrevented && !event.isComposing && this.inListSheet(event.target)
  }
}

// Ctrl+J and nothing else held, on every platform.
export function isToggle(event) {
  return (
    event.ctrlKey && !event.altKey && !event.shiftKey && !event.metaKey && typeof event.key === "string" && event.key.toLowerCase() === "j"
  )
}

function modalOpen() {
  return typeof document !== "undefined" && document.querySelector("dialog:modal") !== null
}

// What the panel and its floating lines may cover: under the top bar,
// and on the desk after the list's column.
function panelSpace() {
  const bar = typeof document !== "undefined" && document.getElementById(TOP_BAR)
  const top = bar ? bar.getBoundingClientRect().bottom : 0
  const whole = area(window.innerWidth, window.innerHeight, top)
  const left = postureFor(window.innerWidth) === "desk" ? listColumn() : 0
  return {...whole, x: whole.x + left, w: Math.max(0, whole.w - left)}
}

// `box` drawn on `el` through the four properties aqua_panel.css places
// the panel and its floating lines by.
function place(el, box) {
  el.style.setProperty("--aqua-x", `${box.x}px`)
  el.style.setProperty("--aqua-y", `${box.y}px`)
  el.style.setProperty("--aqua-w", `${box.w}px`)
  el.style.setProperty("--aqua-h", `${box.h}px`)
}

// The top of the shelf along the screen's foot, or nothing while none is
// drawn.
function shelfTop() {
  const shelf = typeof document !== "undefined" && document.getElementById(SHELF)
  return shelf ? shelf.getBoundingClientRect().top : undefined
}

// The floating line `node` is, or is inside.
function lineOf(node) {
  const el = node && node.nodeType === 1 ? node : node?.parentElement
  return el && typeof el.closest === "function" ? el.closest(LINE) : null
}

function reducedMotion() {
  return typeof window.matchMedia === "function" && window.matchMedia("(prefers-reduced-motion: reduce)").matches
}

function focusIn(root, selector) {
  const el = typeof root.querySelector === "function" && root.querySelector(selector)
  if (el && typeof el.focus === "function") el.focus()
}

function focusButton() {
  const button = typeof document !== "undefined" && document.getElementById(BUTTON)
  if (button) button.focus()
}

// The list's column on the desk: from the screen's left edge to the
// list's right, or none while no list is drawn.
function listColumn() {
  const list = typeof document !== "undefined" && document.getElementById(LIST)
  return list ? Math.max(0, list.getBoundingClientRect().right) : 0
}

function buttonBox() {
  const button = typeof document !== "undefined" && document.getElementById(BUTTON)
  return button ? button.getBoundingClientRect() : null
}

function viewport() {
  return {vw: Math.round(window.innerWidth), vh: Math.round(window.innerHeight)}
}

function same(a, b) {
  return a.x === b.x && a.y === b.y && a.w === b.w && a.h === b.h
}
