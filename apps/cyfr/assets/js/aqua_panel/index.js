// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The Aqua panel's hooks (PrismWeb.AquaPanelLive). The placement math is
// geometry.js's; these only wire the pointer, the keyboard and the window
// to it and draw the result.
//
// `AquaPanel`, on the panel (`#aqua-panel-sheet`), mounts each time the
// panel opens. On the desk it places nothing: aqua_panel.css docks the
// panel at the screen's right edge, and the page beside it narrows. In the
// hand it is a sheet whose handle (`data-aqua-handle`) pulls it, under
// pointer capture, to full height or down to close; the hook draws it
// through four CSS properties on the panel's own style (`--aqua-x`,
// `--aqua-y`, `--aqua-w`, `--aqua-h`), which aqua_panel.css places the
// sheet by and the server's patches leave, and takes them off on the desk.
// A pull that does not settle (cancelled, its capture lost, the window
// losing focus or hidden, the socket gone) ends there and the sheet stands
// at its level. Escape from inside closes the panel and gives focus back to
// its button, unless it is pressed in a dialog the panel holds, or the
// thread's menu or the chat's Insert list is open, which it closes alone.
// In the hand, where the panel covers the page under it, a press on a link
// to a page closes it too.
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
// sends `toggle` on Ctrl+J while no modal prompt is open and Settings does
// not cover it. While the root says `data-showing="list"` the list is
// before the person: in the hand the open panel's sheet, on the desk over
// the canvas. It takes the focus as it comes in, the list itself in the
// hand and its search on the desk, or its People at the server's
// `aqua:people`. Escape from inside it closes the panel in the hand, the
// focus back on the button, as the list's × and the sheet's Escape do; on
// the desk, from the strip too, it leaves the list, and the focus a list
// held as it went is All's.
//
// `AquaStrip`, on the desk's strip of threads (`#aqua-strip`), hides the
// icons that do not fit whole, the latest staying, and marks All with what
// waits or is new among them. The strip is one list to the keyboard: Tab
// enters it at today, and the arrows, Home and End walk what is shown,
// + and All among it. An icon that moves keeps the focus it held.
//
// `AquaFloat`, on the closed panel's floating lines (`#aqua-panel-afloat`,
// inert, so the page under it takes every press), mounts each time the
// panel closes. On the desk aqua_panel.css stands the layer where the
// docked panel stands; in the hand the hook stands it where geometry.js
// `afloat` says, at the screen's foot above Aqua's icon (`BUTTON`),
// and takes its properties off on the desk. Each line the server puts (`[data-afloat-line]`)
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

import {afloat, area, postureFor, pulled, settled, sheet} from "./geometry.js"
import {settingsOpen} from "../hooks/settings_window.js"
import {localTimes} from "../system_layer/index.js"

const TOP_BAR = "topbar"
const BUTTON = "aqua-panel-button"
const PALETTE = "command-palette"
const LIST = "aqua-panel-list"
const PEOPLE = "aqua-panel-people"
const STRIP = "aqua-strip"
const ALL = "aqua-strip-all"
const LINE = "[data-afloat-line]"
const CHAT = "[data-afloat-chat]"
// The chat's Insert (PrismWeb.SharedThreadLive) while its list is open, and
// a link to one of CYFR's pages.
const INSERT_OPEN = '#shared-insert[aria-expanded="true"]'
const PAGE_LINK = "a[data-phx-link]"

// How long a floating line stays after its last change, and how long it
// then takes to fade out.
export const FLOAT_MS = 8000
const FADE_MS = 600

// A pointer that travels less than this is a click, not a pull.
const PULL_MIN_PX = 4

export const AquaPanel = {
  mounted() {
    this.level = "rest"
    this.gesture = null
    this.draw()

    this.onResize = () => this.draw()
    this.onDown = (event) => this.down(event)
    this.onMove = (event) => this.move(event)
    this.onUp = (event) => this.up(event)
    this.onLost = (event) => this.cancel(event)
    this.onClick = (event) => this.click(event)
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
      // So does the chat's open Insert list, on the chat's tab.
      const insert = this.el.dataset.to === "chat" && this.el.querySelector(INSERT_OPEN)
      if (insert) {
        insert.click()
        return insert.focus()
      }
      focusButton()
      this.pushEvent("close", {})
    }

    // The window losing focus, to a frame (whose presses the page never
    // hears) or to another window, ends a pull and closes the menu; so does
    // the page being hidden.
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
    this.handleEvent("aqua:close_menu", () => this.closeMenu())
    this.watchPalette()
  },

  // The socket dropped: a pull under way cannot close the panel, so it
  // ends.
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
    // In the hand the panel covers the page a link in it opens: it gives way.
    if (target.closest(PAGE_LINK) && this.posture() === "hand" && !event.ctrlKey && !event.metaKey && !event.shiftKey)
      this.pushEvent("close", {})
    // A press of the handle switched the level as it ended (`up`): the
    // click it makes is swallowed wherever it lands, which under the
    // sheet's pointer capture is the sheet, not the handle. Enter or Space
    // on the handle, a click no pointer made (`detail` 0), switches it here
    // even after a tap that made no click.
    const pressed = this.pulledLast
    this.pulledLast = false
    if (!target.closest("[data-aqua-handle]") || (pressed && event.detail !== 0)) return
    this.switchLevel()
  },

  switchLevel() {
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

  // In the hand the sheet at its level, or `rect` while a pull runs; on the
  // desk nothing, since the stylesheet docks the panel.
  draw(rect = null) {
    if (this.posture() !== "hand") return unplace(this.el)
    place(this.el, rect ?? sheet(this.level, panelSpace()))
  },

  down(event) {
    if (event.button !== 0 || this.gesture || this.posture() !== "hand") return
    this.pulledLast = false
    const target = event.target
    if (!target.closest || !target.closest("[data-aqua-handle]")) return

    event.preventDefault()
    this.gesture = {y: event.clientY, space: panelSpace(), id: event.pointerId}
    this.el.setPointerCapture(event.pointerId)
    // A release outside the panel, or outside the window, still settles it.
    window.addEventListener("pointerup", this.onUp)
  },

  move(event) {
    const g = this.gesture
    if (!g || event.pointerId !== g.id) return
    this.draw(pulled(this.level, event.clientY - g.y, g.space))
  },

  up(event) {
    const g = this.end(event.pointerId)
    if (!g) return
    const dy = event.clientY - g.y
    this.pulledLast = true
    if (Math.abs(dy) < PULL_MIN_PX) return this.switchLevel()
    const level = settled(this.level, dy, g.space)
    if (level === "closed") {
      this.draw(sheet("rest", g.space))
      return this.pushEvent("close", {})
    }
    this.level = level
    this.draw()
  },

  // A pull that does not settle: the sheet goes back to its level. With an
  // event, only its own pointer's.
  cancel(event = null) {
    if (this.end(event ? event.pointerId : null)) this.draw()
  },

  // The pull of `pointerId` (any, when null) taken off: its capture and its
  // window listener go with it.
  end(pointerId) {
    const g = this.gesture
    if (!g || (pointerId !== null && pointerId !== g.id)) return null
    this.gesture = null
    window.removeEventListener("pointerup", this.onUp)
    if (typeof this.el.hasPointerCapture === "function" && this.el.hasPointerCapture(g.id)) {
      this.el.releasePointerCapture(g.id)
    }
    return g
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
      // The icon may have been drawn after the layer mounted: a line put
      // stands the layer again, before it is painted.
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

  // In the hand above Aqua's icon; on the desk nothing, since the stylesheet
  // stands the layer where the docked panel stands.
  draw() {
    if (postureFor(window.innerWidth) !== "hand") return unplace(this.el)
    place(this.el, afloat(panelSpace(), iconTop()))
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
      if (this.deskEscape(event)) {
        event.preventDefault()
        return this.pushEvent("leave_list", {})
      }
      if (!isToggle(event) || modalOpen()) return
      event.preventDefault()
      if (settingsOpen()) return
      const sheet = this.el.querySelector("#aqua-panel-sheet")
      // Closing from inside the panel gives focus back to its button, as
      // Escape does; a close from the page leaves focus where it was.
      const active = typeof document !== "undefined" ? document.activeElement : null
      if ((sheet && sheet.contains(active)) || this.inListSheet(active)) focusButton()
      this.pushEvent("toggle", {})
    }
    window.addEventListener("keydown", this.onKey)
    this.handleEvent("aqua:people", () => {
      document.getElementById(PEOPLE)?.focus()
    })
  },

  updated() {
    const showing = this.el.dataset?.showing
    if (showing === this.showing) return
    this.showing = showing
    const list = typeof document !== "undefined" && document.getElementById(LIST)
    if (!list) return
    if (this.listIsSheet()) return list.focus()
    if (postureFor(window.innerWidth) === "hand") return
    if (showing === "list") return focusIn(list, 'input[type="search"]')
    if (list.contains(document.activeElement)) document.getElementById(ALL)?.focus()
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

  // Escape while the list stands over the canvas, from inside it or the
  // strip.
  deskEscape(event) {
    return (
      event.key === "Escape" &&
      !event.defaultPrevented &&
      !event.isComposing &&
      this.el.dataset?.showing === "list" &&
      postureFor(window.innerWidth) !== "hand" &&
      Boolean(event.target?.closest?.(`#${LIST}, #${STRIP}`))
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

export const AquaStrip = {
  mounted() {
    this.onKey = (event) => this.walk(event)
    this.el.addEventListener("keydown", this.onKey)
    if (typeof ResizeObserver === "function") {
      this.sized = new ResizeObserver(() => this.fit())
      this.sized.observe(this.el)
    }
    this.fit()
  },

  beforeUpdate() {
    const active = document.activeElement
    this.held = this.el.contains(active) ? active : null
  },

  updated() {
    this.fit()
    const held = this.held
    this.held = null
    if (!held) return
    if (held.closest("[hidden]")) return document.getElementById(ALL)?.focus()
    // Only a focus the patch lost: one moved elsewhere meanwhile stays.
    if (!document.activeElement || document.activeElement === document.body) held.focus()
  },

  destroyed() {
    if (this.sized) this.sized.disconnect()
  },

  // Today's icon always stands; after it the first that ends past the foot
  // of the room the strip leaves them goes, with every one after it.
  fit() {
    const threads = this.el.querySelector("ul")
    const all = this.el.querySelector(`#${ALL}`)
    if (!threads || !all) return
    const icons = Array.from(threads.children)
    for (const icon of icons) icon.hidden = false
    const room = threads.clientHeight
    const past = icons.findIndex((icon, i) => i > 0 && icon.offsetTop + icon.offsetHeight > room + 1)
    const hidden = past === -1 ? [] : icons.slice(past)
    const waits = hidden.some((icon) => icon.dataset.waits)
    const fresh = hidden.some((icon) => icon.dataset.new)
    for (const icon of hidden) icon.hidden = true
    all.toggleAttribute("data-waits", waits)
    all.toggleAttribute("data-new", fresh)
    all.setAttribute("aria-label", `All your threads${waits ? ", more need you" : fresh ? ", more are new" : ""}`)
  },

  // What the arrows walk, in order.
  stops() {
    return Array.from(this.el.querySelectorAll("button")).filter((button) => !button.closest("[hidden]"))
  },

  walk(event) {
    if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return
    const stops = this.stops()
    const at = stops.indexOf(event.target)
    if (at === -1) return
    const to = {ArrowDown: at + 1, ArrowUp: at - 1, Home: 0, End: stops.length - 1}[event.key]
    if (to === undefined) return
    event.preventDefault()
    stops[to]?.focus()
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

// What the sheet and its floating lines may cover in the hand: the screen
// under the top bar.
function panelSpace() {
  const bar = typeof document !== "undefined" && document.getElementById(TOP_BAR)
  const top = bar ? bar.getBoundingClientRect().bottom : 0
  return area(window.innerWidth, window.innerHeight, top)
}

// The four properties aqua_panel.css places the sheet and its floating
// lines by in the hand.
const PLACED = ["--aqua-x", "--aqua-y", "--aqua-w", "--aqua-h"]

// `box` drawn on `el` through those properties.
function place(el, box) {
  const [x, y, w, h] = PLACED
  el.style.setProperty(x, `${box.x}px`)
  el.style.setProperty(y, `${box.y}px`)
  el.style.setProperty(w, `${box.w}px`)
  el.style.setProperty(h, `${box.h}px`)
}

// Those properties taken off `el`, as on the desk.
function unplace(el) {
  for (const name of PLACED) el.style.removeProperty(name)
}

// The top of Aqua's icon, or nothing while none is drawn.
function iconTop() {
  const icon = typeof document !== "undefined" && document.getElementById(BUTTON)
  return icon ? icon.getBoundingClientRect().top : undefined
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
