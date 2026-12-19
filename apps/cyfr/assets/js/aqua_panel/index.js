// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The Aqua panel's hooks (PrismWeb.AquaPanelLive). aqua_panel.css places
// the strip, the list, the panel and its floating lines at every width;
// these wire the keyboard and the page to them.
//
// `AquaPanel`, on the panel (`#aqua-panel-sheet`), mounts each time a
// thread or a chat opens. Escape from inside closes the panel and gives focus
// back to Aqua's button, unless it is pressed in a dialog the panel holds,
// or the thread's menu or the chat's Insert list is open, which it closes
// alone. In the hand, where the panel covers the page under it, a press on
// a link to a page closes it too. The server's `aqua:compose` moves the
// focus into the message box.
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
// not cover it. While the root says `data-showing="list"` a door's list is
// before the person. It takes the focus as it comes in: the list itself in
// the hand, its search on the desk, or its People at the server's
// `aqua:people`. Escape inside it leaves it (`leave_list`), and in the hand
// closes the panel. Left without a pick (`aqua:left`), the focus is the
// door's that opened it; at a pick, the panel's. It runs the clock of the
// gold stars in the strip and the lists (`sparkle.js`).
//
// `AquaStrip`, on the strip (`#aqua-strip`), hides the icons that do not
// fit whole, the latest staying. The strip is one list to the keyboard:
// Tab enters it at today, and the arrows, Home and End walk what is shown,
// + and the foot's buttons among it. An icon that moves keeps the focus it
// held.
//
// `AquaFloat`, on the closed panel's floating lines (`#aqua-panel-afloat`,
// inert, so the page under it takes every press), mounts each time the
// panel closes. Each line the server puts (`[data-afloat-line]`)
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

import {postureFor} from "./geometry.js"
import {settingsOpen} from "../hooks/cover.js"
import {localTimes} from "../system_layer/index.js"
import {sparkles} from "./sparkle.js"

const BUTTON = "aqua-panel-button"
const PALETTE = "command-palette"
const LIST = "aqua-panel-list"
const SHEET = "aqua-panel-sheet"
const PEOPLE = "aqua-panel-people"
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

export const AquaPanel = {
  mounted() {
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
      // So does the chat's open Insert list.
      const insert = this.el.dataset.to === "chat" && this.el.querySelector(INSERT_OPEN)
      if (insert) {
        insert.click()
        return insert.focus()
      }
      focusButton()
      this.pushEvent("close", {})
    }

    // The window losing focus, to a frame (whose presses the page never
    // hears) or to another window, closes the menu; so does the page being
    // hidden.
    this.onBlur = () => this.closeMenu()
    this.onVisibility = () => {
      if (document.visibilityState === "hidden") this.closeMenu()
    }

    window.addEventListener("blur", this.onBlur)
    window.addEventListener("pointerdown", this.onOutside, true)
    if (typeof document !== "undefined") document.addEventListener("visibilitychange", this.onVisibility)
    this.el.addEventListener("keydown", this.onKey)
    this.el.addEventListener("click", this.onClick)
    this.handleEvent("aqua:close_menu", () => this.closeMenu())
    this.handleEvent("aqua:compose", () => focusIn(this.el, "#aqua-panel-pane-textarea"))
    this.watchPalette()
  },

  destroyed() {
    window.removeEventListener("blur", this.onBlur)
    window.removeEventListener("pointerdown", this.onOutside, true)
    if (typeof document !== "undefined") document.removeEventListener("visibilitychange", this.onVisibility)
    if (this.palette) this.palette.disconnect()
  },

  click(event) {
    const target = event.target
    if (!target || !target.closest) return
    if (target.closest("[data-aqua-menu-toggle]")) return this.menuOpen() ? this.closeMenu() : this.openMenu()
    // In the hand the panel covers the page a link in it opens: it gives way.
    if (target.closest(PAGE_LINK) && inHand() && !event.ctrlKey && !event.metaKey && !event.shiftKey)
      this.pushEvent("close", {})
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
  }
}

export const AquaFloat = {
  mounted() {
    this.timers = new Map()
    this.watch = new MutationObserver((records) => {
      for (const record of records) this.changed(record)
    })
    this.watch.observe(this.el, {childList: true, subtree: true, characterData: true, attributes: true})
    this.handleEvent("aqua:afloat_chats", ({chats}) => this.keepChats(chats))
    for (const line of this.el.querySelectorAll(LINE)) {
      localTimes(line)
      this.keep(line)
    }
  },

  destroyed() {
    this.watch.disconnect()
    for (const timer of this.timers.values()) clearTimeout(timer)
    this.timers.clear()
    for (const line of this.el.querySelectorAll(LINE)) line.remove()
  },

  // A line put, or changed anywhere inside, stays FLOAT_MS more; a line put
  // has its times written in the reader's zone, which is a change inside it
  // and no line put. A line taken away changes only the list around it,
  // which is no line.
  changed(record) {
    const added = record.type === "childList" ? Array.from(record.addedNodes) : []
    for (const node of [record.target, ...added]) {
      const line = lineOf(node)
      if (line) this.keep(line)
    }
    for (const line of added.filter((node) => lineOf(node) === node)) localTimes(line)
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
      if (!isToggle(event) || modalOpen()) return
      event.preventDefault()
      if (settingsOpen()) return
      // Closing from inside the panel or a list gives focus back to Aqua's
      // button, as Escape does; a close from the page leaves focus where
      // it was.
      if ([byId(SHEET), byId(LIST)].some((el) => el && el.contains(focused()))) focusButton()
      this.pushEvent("toggle", {})
    }
    // Escape inside the list leaves it, and nothing beneath it.
    this.onListKey = (event) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) return
      if (!event.target?.closest?.(`#${LIST}`) || this.el.dataset?.showing !== "list") return
      event.preventDefault()
      if (!inHand()) return this.pushEvent("leave_list", {})
      focusButton()
      this.pushEvent("close", {})
    }
    window.addEventListener("keydown", this.onKey)
    this.el.addEventListener("keydown", this.onListKey)
    this.handleEvent("aqua:people", () => byId(PEOPLE)?.focus())
    this.handleEvent("aqua:left", ({to}) => byId(to)?.focus())
    this.sparkles = sparkles(this.el)
  },

  updated() {
    this.sparkles.updated()
    const showing = this.el.dataset?.showing
    const turned = showing !== this.showing
    this.showing = showing
    if (!turned) return
    if (showing === "list") return this.enter()
    // A pick: the focus goes from the list to the panel it opened. A list
    // left without one names where the focus goes next (`aqua:left`).
    const at = focused()
    if (!at || at === document.body || byId(LIST)?.contains(at)) byId(SHEET)?.focus()
  },

  destroyed() {
    window.removeEventListener("keydown", this.onKey)
    this.sparkles.destroyed()
  },

  enter() {
    const list = byId(LIST)
    if (!list) return
    if (inHand()) list.focus()
    else focusIn(list, 'input[type="search"]')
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
    this.held = this.el.contains(focused()) ? focused() : null
  },

  updated() {
    // Only a focus the patch lost: one moved elsewhere meanwhile stays.
    const at = focused()
    if (this.held && (!at || at === document.body)) this.held.focus()
    this.held = null
    this.fit()
  },

  destroyed() {
    if (this.sized) this.sized.disconnect()
  },

  // Today's icon always stands; after it the first that ends past the foot
  // of the room the strip leaves them goes, with every one after it. The
  // doors at the foot count what is new behind them, shown or not.
  fit() {
    const threads = this.el.querySelector("ul")
    if (!threads) return
    const icons = Array.from(threads.children)
    for (const icon of icons) icon.hidden = false
    const room = threads.clientHeight
    const past = icons.findIndex((icon, i) => i > 0 && icon.offsetTop + icon.offsetHeight > room + 1)
    const hidden = past === -1 ? [] : icons.slice(past)
    const at = focused()
    if (hidden.some((icon) => icon.contains(at))) focusButton()
    for (const icon of hidden) icon.hidden = true
  },

  // What the arrows walk, in order.
  stops() {
    return Array.from(this.el.querySelectorAll("button, a[href]")).filter(
      (stop) =>
        !stop.closest("[hidden], [popover]:not(:popover-open)") &&
        (typeof stop.getClientRects !== "function" || stop.getClientRects().length > 0)
    )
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

const byId = (id) => (typeof document !== "undefined" && document.getElementById(id)) || null
const focused = () => (typeof document !== "undefined" && document.activeElement) || null
const inHand = () => postureFor(window.innerWidth) === "hand"

function focusButton() {
  byId(BUTTON)?.focus()
}
