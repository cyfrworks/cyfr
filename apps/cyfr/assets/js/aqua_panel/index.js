// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The Aqua panel's hooks (PrismWeb.AquaPanelLive). aqua_panel.css places
// the strip, the panel and its floating lines at every width; these wire the keyboard and the page to them.
//
// `AquaPanel`, on the panel (`#aqua-panel-sheet`), mounts each time a
// thread or a chat opens. Escape from inside closes the panel and gives focus
// back to Aqua's button, unless it is pressed in a dialog the panel holds,
// or the thread's menu or the chat's Insert list is open, which it closes
// alone. In the hand, where the panel covers the page under it, a press on
// a link to a page closes it too. The server's `aqua:compose` moves the
// focus into the message box.
//
// The menu of what the panel shows (the thread pane's
// `#aqua-panel-pane-menu`, or a chat's `#shared-more`, opened by
// the header's `data-aqua-menu-toggle`) is an element of the panel, under
// the command palette like the rest of it. The hook shows and hides it:
// the toggle opens it and gives it the focus, and the toggle again, a press
// beside it, a key pressed beside it, the focus coming to anything but it
// and its toggle, an act of
// its own (`data-menu-act`), a choice of its own (`data-menu-choice`) or a
// form of it sent, Escape inside it, the window losing focus and the palette
// opening close it. So does the panel showing another thread or chat
// (`data-subject`), by whatever road: the acts of an open menu are redrawn
// for the one that came. The panel closing removes it. On the hand's canvas
// side the panel is its head alone and holds no menu until the toggle asks
// the server for it (`menu`); each menu says as it comes (`aqua:menu`), and
// the one asked for opens then, unless another thread or chat came first. A
// press beside an open menu lands on the panel's own sheet over everything
// (aqua_panel.css) and a key beside it is kept, so either closes the menu
// and does nothing to what is under it.
//
// The head and the band under it are measured as they change, and what they
// take is said to the stylesheet (--head-tall), which keeps it off the
// hand's canvas.
//
// `AquaPanelKeys`, on the panel's root, which is drawn open or closed,
// tells the panel what the page is to the person (`screen`): whether it is
// the hand's, and whether their browser shows it. It sends `toggle` on
// Ctrl+J while no modal prompt is open and Settings does not cover it. New's card takes the focus as it opens, on its People
// (`aqua:people`); Escape inside it and a press on the canvas, whose frame
// takes the focus, close it and nothing beneath it, and
// a focus that went with it goes back to New (`aqua:left`), one the person
// put elsewhere staying. Back at the strip
// (`aqua:strip`) the focus is the row's of the thread on screen, the one
// pressed last where it has several, else the chosen tab's; in the hand, a
// thread come before the person takes it.
// There a thread opened from the strip is an entry of the browser's history
// of its own, over the strip's, so Back is to the strip as the way back in
// its head is; and Escape goes back from a canvas as from its messages.
//
// `AquaStrip`, on the strip (`#aqua-strip`), brings the thread on screen in
// sight in the list as it comes to be shown, by whichever of its rows, and
// says where the words of the row under the pointer or the keyboard stand,
// and puts them away once that row is pressed. The strip is one list to the
// keyboard: Tab enters it at its tabs, then at their first thread, and the
// arrows, Home and End walk all of it, the tabs, + and the foot's buttons
// among it. An icon that moves keeps the focus it held.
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
import {threadOf} from "../hooks/shell_page.js"
import {localTimes} from "../system_layer/index.js"

const BUTTON = "aqua-panel-button"
const PALETTE = "command-palette"
const CARD = "aqua-strip-people"
const START = "aqua-strip-start"
const STRIP = "aqua-strip"
const SHEET = "aqua-panel-sheet"
const PEOPLE = "aqua-panel-people"
// The menu of a thread and of a chat, one of them open at a time.
const MENUS = "#aqua-panel-pane-menu, #shared-more"
const TOGGLE = "[data-aqua-menu-toggle]"
const HEAD = ".aqua-panel-head"
const BAND = ".aqua-panel-band"
const MODIFIERS = new Set(["Control", "Alt", "Shift", "Meta", "AltGraph", "CapsLock"])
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
    this.subject = this.el.dataset.subject
    this.onOutside = (event) => {
      if (!(this.menuOpen() || this.wanted) || !event.target || !event.target.closest) return
      // The sheet under the open menu takes the whole press (`click`).
      if (event.type === "pointerdown" && this.onSheet(event)) return
      if (!event.target.closest(`${MENUS}, ${TOGGLE}`)) this.closeMenu()
    }

    // On the sheet a press moves no focus, which would close the menu and
    // leave the rest of the press to what is under it. A selection dragged
    // out of the menu ends there and is no press of it.
    this.onDown = (event) => {
      this.pressed = this.onSheet(event)
      if (this.pressed) event.preventDefault()
    }
    // A key with the menu open is the menu's. The desktop's chord from
    // inside it, or any key from elsewhere, as after a patch took what had
    // the focus, closes it and goes no further.
    this.onStray = (event) => {
      if (!this.menuOpen() || MODIFIERS.has(event.key) || event.key === "Tab") return
      const chord = event.ctrlKey && event.altKey
      if (!chord && event.target?.closest?.(`${MENUS}, ${TOGGLE}`)) return
      event.preventDefault()
      event.stopImmediatePropagation()
      this.closeMenu()
      focusIn(this.el, TOGGLE)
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
        return focusIn(this.el, TOGGLE)
      }
      // So does the chat's open Insert list.
      const insert = this.el.dataset.to === "chat" && this.el.querySelector(INSERT_OPEN)
      if (insert) {
        insert.click()
        return insert.focus()
      }
      if (inHand()) return this.pushEvent("strip", {})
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
    window.addEventListener("focusin", this.onOutside, true)
    window.addEventListener("keydown", this.onStray, true)
    this.el.addEventListener("mousedown", this.onDown)
    if (typeof document !== "undefined") document.addEventListener("visibilitychange", this.onVisibility)
    this.el.addEventListener("keydown", this.onKey)
    this.el.addEventListener("click", this.onClick)
    this.el.addEventListener("submit", (event) => this.acted(event))
    this.el.addEventListener("change", (event) => event.target?.closest?.("[data-menu-choice]") && this.acted(event))
    this.el.addEventListener("aqua:menu", () => this.wanted && this.openMenu())
    this.handleEvent("aqua:compose", () => focusIn(this.el, "#aqua-panel-pane-textarea"))
    this.watchPalette()
    this.measure()
  },

  updated() {
    if (this.el.dataset.subject === this.subject) return
    const was = this.subject
    this.subject = this.el.dataset.subject
    // The thread read for the menu asked for, where the panel held none:
    // the menu is still to come. Asked for of a thread that has gone, it
    // does not.
    if (this.wanted && !was) return
    const held = focused()?.closest?.(MENUS)
    this.closeMenu()
    if (held) focusIn(this.el, TOGGLE)
  },

  destroyed() {
    window.removeEventListener("blur", this.onBlur)
    window.removeEventListener("pointerdown", this.onOutside, true)
    window.removeEventListener("focusin", this.onOutside, true)
    window.removeEventListener("keydown", this.onStray, true)
    if (this.sized) this.sized.disconnect()
    if (typeof document !== "undefined") document.documentElement?.style?.removeProperty("--head-tall")
    if (typeof document !== "undefined") document.removeEventListener("visibilitychange", this.onVisibility)
    if (this.palette) this.palette.disconnect()
  },

  click(event) {
    const target = event.target
    if (!target || !target.closest) return
    if (this.pressed && this.onSheet(event)) {
      this.closeMenu()
      return focusIn(this.el, TOGGLE)
    }
    if (target.closest(TOGGLE)) return this.menuOpen() ? this.closeMenu() : this.openMenu()
    if (target.closest("[data-menu-act]")) return this.acted(event)
    // In the hand the panel covers the page a link in it opens: it gives way.
    if (target.closest(PAGE_LINK) && inHand() && !event.ctrlKey && !event.metaKey && !event.shiftKey)
      this.pushEvent("close", {})
  },

  // The open menu's own act, pressed, chosen or sent: it closes, the focus
  // back on its button, so nothing it holds is there to press on what comes
  // next.
  acted(event) {
    if (!this.menuOpen() || !event.target.closest(MENUS)) return
    this.closeMenu()
    focusIn(this.el, TOGGLE)
  },

  // A press on the sheet under the open menu, which is the panel's own.
  onSheet(event) {
    return event.target === this.el && this.menuOpen()
  },

  // What the head and the band take of the screen, from its top.
  measure() {
    if (typeof ResizeObserver === "undefined") return
    const parts = [HEAD, BAND].map((id) => this.el.querySelector(id))
    const say = () => {
      const tall = parts[1].getBoundingClientRect().bottom
      if (tall > 0) document.documentElement.style.setProperty("--head-tall", `${tall}px`)
    }
    this.sized = new ResizeObserver(say)
    for (const part of parts) this.sized.observe(part)
    say()
  },

  menu() {
    const id = this.el.dataset.to === "chat" ? "shared-more" : "aqua-panel-pane-menu"
    return typeof this.el.querySelector === "function" ? this.el.querySelector(`#${id}`) : null
  },

  menuOpen() {
    const menu = this.menu()
    return menu !== null && !menu.hidden
  },

  openMenu() {
    const menu = this.menu()
    if (!menu) {
      if (!this.wanted) this.pushEvent("menu", {})
      this.wanted = true
      return
    }
    this.wanted = false
    menu.hidden = false
    this.markToggle(true)
    menu.focus()
  },

  // Both menus, since the one left open may be the other side's.
  closeMenu() {
    this.wanted = false
    for (const menu of this.el.querySelectorAll(MENUS)) menu.hidden = true
    this.markToggle(false)
  },

  markToggle(open) {
    const toggle = this.el.querySelector(TOGGLE)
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
    // Aqua takes the person to a thread their message asked for: whatever
    // held the keyboard lets it go to the panel's sheet, where a key typed
    // on reaches no box and none of the desktop's keys (`desktopKey`), and
    // the box of the thread or chat it comes to takes none.
    this.handleEvent("aqua:taken", () => {
      const active = focused()
      if (active && active !== document.body && typeof active.blur === "function") active.blur()
      byId(SHEET)?.focus()
    })
    this.onKey = (event) => {
      if (!isToggle(event) || modalOpen()) return
      event.preventDefault()
      if (settingsOpen()) return
      // Closing from inside the panel gives focus back to Aqua's tab, as
      // Escape does; a close from the page leaves focus where it was.
      if (byId(SHEET)?.contains(focused())) focusButton()
      this.pushEvent("toggle", {})
    }
    this.onEscape = (event) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing || !this.atCanvas()) return
      event.preventDefault()
      this.pushEvent("strip", {})
    }
    this.onBack = (event) => {
      if (!event.state?.strip) return
      this.over = false
      if (inHand()) this.pushEvent("strip", {at: threadOf(window.location.href, window.location.origin)})
    }
    this.onCardKey = (event) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) return
      if (!event.target?.closest?.(`#${CARD}`)) return
      event.preventDefault()
      this.pushEvent("close_people", {})
    }
    // A press on the canvas is its frame's, which the page never hears: the
    // frame takes the focus instead. One outside the card within the page is
    // the card's own (`phx-click-away`).
    this.onBlur = () => {
      if (byId(CARD) && focused()?.tagName === "IFRAME") this.pushEvent("close_people", {})
    }
    this.onScreen = () => this.tell()
    window.addEventListener("resize", this.onScreen)
    document.addEventListener("visibilitychange", this.onScreen)
    window.addEventListener("keydown", this.onKey)
    window.addEventListener("keydown", this.onEscape)
    window.addEventListener("popstate", this.onBack)
    window.addEventListener("blur", this.onBlur)
    this.el.addEventListener("keydown", this.onCardKey)
    this.handleEvent("aqua:people", () => byId(PEOPLE)?.focus())
    this.handleEvent("aqua:left", () => {
      if (lost()) byId(START)?.focus()
    })
    // The row pressed last, since the thread may have one under each of its
    // tags.
    this.onPress = (event) => {
      const row = event.target?.closest?.(`#${STRIP} li`)
      if (row) this.row = row.id
    }
    this.el.addEventListener("click", this.onPress)
    this.handleEvent("aqua:strip", () => {
      const strip = byId(STRIP)
      const rows = Array.from(strip?.querySelectorAll("ul [aria-current]") || [])
      const at = rows.find((row) => row.closest("li")?.id === this.row) || rows[0] || strip?.querySelector('[role="tab"][aria-selected="true"]')
      at?.focus()
    })
    this.tell()
  },

  // The panel's view is another after a reconnect, and knows nothing yet.
  disconnected() {
    this.told = null
  },

  reconnected() {
    this.tell()
  },

  // Said first and at each turn: the view decides by the posture what the
  // hand shows, and marks nothing read in a page the browser does not show.
  tell() {
    const screen = {posture: postureFor(window.innerWidth), shown: document.visibilityState !== "hidden"}
    if (this.told && screen.posture === this.told.posture && screen.shown === this.told.shown) return
    this.told = screen
    this.pushEvent("screen", screen)
  },

  updated() {
    const showing = this.el.dataset?.showing
    const turned = showing !== this.showing
    this.showing = showing
    if (!turned || showing !== "thread" || !inHand()) return
    this.enter()
    if (lost() || byId(STRIP)?.contains(focused())) byId(SHEET)?.focus()
  },

  // A thread come over the strip: the strip's entry is marked, and the
  // thread has the next, whose address the shell then writes. A thread opened
  // from a strip come back to by its head takes the place of the one before.
  enter() {
    if (this.over) return
    this.over = true
    history.replaceState({...history.state, strip: true}, "")
    history.pushState({...history.state, strip: false}, "")
  },

  // The hand at a canvas with nothing over it that Escape is for: no
  // tincture full on it, no page, prompt, menu or picture.
  atCanvas() {
    return (
      inHand() && this.el.dataset.showing === "thread" && !this.el.dataset.open && !settingsOpen() && !modalOpen() &&
      !byId("shell-page")?.dataset.frame &&
      !document.querySelector(':popover-open, #shell-large-view, #command-palette[data-open="true"]')
    )
  },

  destroyed() {
    window.removeEventListener("keydown", this.onKey)
    window.removeEventListener("keydown", this.onEscape)
    window.removeEventListener("popstate", this.onBack)
    window.removeEventListener("blur", this.onBlur)
    window.removeEventListener("resize", this.onScreen)
    document.removeEventListener("visibilitychange", this.onScreen)
  }
}

export const AquaStrip = {
  mounted() {
    this.onKey = (event) => this.walk(event)
    this.onRow = (event) => this.at(event.target?.closest?.(".aqua-strip-row"))
    this.el.addEventListener("keydown", this.onKey)
    this.el.addEventListener("pointerover", this.onRow)
    this.el.addEventListener("focusin", this.onRow)
    this.el.addEventListener("click", (event) => {
      this.pressed = event.target?.closest?.("li")?.id
      this.quiet = event.target?.closest?.(".aqua-strip-row")
      this.tips(!this.quiet)
    })
    this.el.addEventListener("pointerleave", () => this.at(null))
    // The row the keyboard goes to once a heading's rest is drawn or gone,
    // or older threads are drawn.
    this.handleEvent("aqua:row", ({row}) => byId(row)?.querySelector("button")?.focus())
    this.show()
  },

  beforeUpdate() {
    this.held = this.el.contains(focused()) ? focused() : null
  },

  updated() {
    // Only a focus the patch lost: one moved elsewhere meanwhile stays.
    if (this.held && lost()) this.held.focus()
    this.held = null
    this.show()
  },

  // Where the row's words stand: the row scrolls, they do not. And whether
  // the strip cuts its name, which they then say whole.
  at(row) {
    if (row !== this.quiet) this.tips(true)
    if (!row) return
    const name = row.querySelector(".aqua-strip-name")
    row.toggleAttribute("data-cut", name !== null && name.scrollWidth > name.clientWidth)
    const {top, height} = row.getBoundingClientRect()
    document.documentElement.style.setProperty("--strip-tip", `${top + height / 2}px`)
  },

  // A row pressed says no more over what it opened, until the pointer or
  // the keyboard has been elsewhere. Kept on the page, where no patch of the
  // row takes it.
  tips(shown) {
    if (shown) this.quiet = null
    document.documentElement.toggleAttribute("data-strip-quiet", !shown)
  },

  // Another tab's list begins at its top, and the thread on screen is
  // brought in sight as it comes to be shown, never while the person
  // scrolls past it or folds a heading. It has a row under each of its
  // tags: the one pressed stays where the finger is, however little of it
  // is in sight; of the others, one any part of which is in sight is
  // brought whole, before any further off.
  show() {
    const tab = this.el.querySelector('[role="tab"][aria-selected="true"]')?.id
    const list = this.el.querySelector("ul")
    const id = list?.dataset.shown
    if (list && tab !== this.tab) list.scrollTop = 0
    if (list && (tab !== this.tab || id !== this.shown)) {
      const rows = Array.from(list.querySelectorAll("[aria-current]"))
      const {top, bottom} = list.getBoundingClientRect()
      const seen = (row) => {
        const at = row.getBoundingClientRect()
        return at.bottom > top && at.top < bottom
      }
      if (!rows.some((row) => row.closest("li")?.id === this.pressed)) (rows.find(seen) || rows[0])?.scrollIntoView({block: "nearest"})
      this.pressed = null
    }
    this.tab = tab
    this.shown = id
  },

  // What the arrows walk, in order.
  stops() {
    return Array.from(this.el.querySelectorAll("button, a[href]")).filter((stop) => stop.getClientRects().length > 0)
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
// No element has the focus, as after a patch took the one that had it.
const lost = () => !focused() || focused() === document.body
const inHand = () => postureFor(window.innerWidth) === "hand"

function focusButton() {
  byId(BUTTON)?.focus()
}
