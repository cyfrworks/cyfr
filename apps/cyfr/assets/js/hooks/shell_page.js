// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The desktop's own hook (PrismWeb.ShellLive, on #shell-page). The desktop
// is a LiveView of its own beside the page's, so it moves the page rather
// than itself, and reads the page's address rather than its own: it has
// none.
//
// The shell's `navigate` (a desktop's `settings` verb) moves the page's
// LiveView to the Dashboard page named, which opens as the overlay over
// the desktop, the desktop and its frames untouched; with `replace` the
// move takes the current address's place in the history, as the shell's
// own move to the address of the thread it shows does. A move that names
// the thread it leaves (`left`, Aqua's showing of another) keeps that in
// the entry left, so Back to an address that names no thread, the daily
// thread's, is to it. The desktop's own
// address with `?publisher=&tincture_name=` (the palette's and Aqua's focus
// on a tincture, PrismWeb.DesktopLive) is handed to the shell as
// `focus_named`, once: the shell's answer names the address of the thread
// it shows, which replaces the named one, and with `?shell=threads&ref=<id>` (the
// palette's threads, the ref optional) as the shell's key `shell_key`. A
// thread's address, `/a/<athanor>/workspace/<id>`, a workspace thread's or
// a shared thread's, is a desktop address too, handed to the shell as
// `switch_canvas` naming that thread, marked `first` when it is the address
// the shell itself begins at, and otherwise each time the person moves the
// page there (`phx:navigate`: Back, Forward, a link), never when the page
// arrives where the shell's own `navigate` sent it, which is no news to the
// shell. Each names the number of the shell's last `navigate` the hook had
// taken when the page got there (`seen`: the push's `move`, 0 before any
// and again from the shell's rejoin, whose new view numbers afresh): the
// shell takes one reached before its latest move of the page as stale, so
// whatever crosses within a round trip, the address and the shell end on
// one thread. A visit's address, `/visit/<share>`, is handed to the shell as
// `open_visit` naming the share, and replaced by the address the shell
// answers with, as a named one is.
// Each is read when the hook mounts and after each move of the page.
//
// The shell's `download` (a thread's canvas showing a file that is no
// picture) fetches the file's address as a download, the page staying
// where it is.
//
// After each move of the page, and when the shell joins again, it tells the
// shell the page's address (`page_shown`, its path), which the shell reads
// as the router does to know whether a Dashboard page is now drawn over the
// desktop, so the prompts the desktop raises on its own wait behind the
// page rather than stand modal over its asks.
//
// The shell tells it each thread it comes to show (`thread_shown`: a
// thread's id, or null for the daily thread), which it keeps in
// the page's history entry, that id and nothing else, after each move of
// the page too. When the shell begins (this hook's mount, or the shell's
// rejoin) on an address that names no thread, the thread the entry held is
// handed to the shell as `switch_canvas` marked `held`, and the shell takes
// it only under a Dashboard page: a reload or a reconnect keeps the thread
// under the page. A rejoin's own `thread_shown` (the new shell's daily
// thread) can reach the entry before the rejoin is told, so the entry is
// read when the socket drops.
//
// It tells the shell when the system moves between light and dark
// (`scheme`), which the socket's connect told it first (app.js). The shell
// tells it the person's own choice of the two (`theme`: `light`, `dark`, or
// null for the system's), and the page's theme-color then declares the
// ground of that mode in place of the system's, so what stands around the
// page, a browser's bar or the CYFR app's rail, shows the mode the page
// does (`themeColors`).
//
// The picker's keys are the desktop's: an arrow, Enter or Escape typed on
// the desktop is handed to the shell as `keynav`, Escape naming the window
// the shell shows (this element's `data-frame`) as a Close press names
// it, so one typed on a window since gone closes no other; and one typed into a
// field or on a control (a button, a link: Enter on the dock's Aqua is
// the button's, never also the picker's launch), with a modifier held, or
// anywhere inside what stands over the
// desktop (the page's layer: a Dashboard page, the palette; the strip of
// threads, the list and the panel; the shell's large view; an open dialog)
// stays there, so no key typed in a form launches or closes an app; and
// while Settings is over the desktop none is the desktop's.

import {covered} from "./cover.js"

// The page's theme-color declarations, each for one setting of the system
// (its `media`), given the ground of the person's `theme`, or each its own
// again where they left it to the system. `grounds` is the system's own
// two, kept as the page first declared them.
export function themeColors(metas, theme, grounds) {
  for (const meta of metas) {
    const own = grounds.get(meta)
    const chosen = theme && [...grounds.entries()].find(([m]) => m.media.includes(theme))?.[1]
    meta.content = chosen || own
  }
}

const KEYS = new Set(["ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Enter", "Escape"])
const OVER = "#page-layer, #aqua-strip, #aqua-strip-people, #aqua-panel-sheet, #shell-large-view, #walkthrough, dialog[open]"

// Whether a key event is the desktop's to hear.
export function desktopKey(event) {
  if (!KEYS.has(event.key) || covered()) return false
  if (event.ctrlKey || event.altKey || event.metaKey) return false
  const target = event.target
  if (!target || typeof target.closest !== "function") return true
  if (target.isContentEditable) return false
  if (target.closest("input, textarea, select, [contenteditable], button, a[href]")) return false
  return target.closest(OVER) === null
}

// The desktop's own addresses: `/`, `/a` and `/a/<athanor>`, and a
// thread's, `/a/<athanor>/workspace/<id>`, which names the thread.
const DESKTOP = /^\/(?:a(?:\/[^/]+)?)?\/?$/
const THREAD = /^\/a\/[^/]+\/workspace\/([^/]+)\/?$/

// A visit's address, `/visit/<share>`, which names the share and nothing
// after it.
const VISIT = /^\/visit\/([^/]+)$/

// A desktop address of this origin as a URL, or null.
function desktopUrl(href, origin) {
  let url
  try {
    url = new URL(href, origin)
  } catch {
    return null
  }
  return url.origin === origin && DESKTOP.test(url.pathname) ? url : null
}

// The keys an address may name: the person's threads.
const SHELL_KEYS = new Set(["threads"])

// The shell's key a desktop address names, or null.
export function shellKeyOf(href, origin) {
  const url = desktopUrl(href, origin)
  const key = url && url.searchParams.get("shell")
  return SHELL_KEYS.has(key) ? key : null
}

// What the shell is handed for a desktop address, or null: its key, and
// for the person's threads the thread `ref` names, when it names one.
function shellAsk(href, origin) {
  const key = shellKeyOf(href, origin)
  if (!key) return null
  const ref = key === "threads" ? desktopUrl(href, origin).searchParams.get("ref") : null
  return ref ? {key, ref} : {key}
}

// The thread an address of this origin names, any id, or null.
export function threadOf(href, origin) {
  let url
  try {
    url = new URL(href, origin)
  } catch {
    return null
  }
  const named = url.origin === origin && THREAD.exec(url.pathname)
  if (!named) return null
  try {
    return decodeURIComponent(named[1])
  } catch {
    return null
  }
}

// The share a visit's address of this origin names, or null.
export function visitOf(href, origin) {
  let url
  try {
    url = new URL(href, origin)
  } catch {
    return null
  }
  const named = url.origin === origin && VISIT.exec(url.pathname)
  if (!named) return null
  try {
    return decodeURIComponent(named[1])
  } catch {
    return null
  }
}

// The tincture a desktop address asks the picker to show, or null.
export function focusOf(href, origin) {
  const url = desktopUrl(href, origin)
  if (!url) return null
  const publisher = url.searchParams.get("publisher")
  const name = url.searchParams.get("tincture_name")
  return publisher && name ? {publisher, name} : null
}

// The thread a history entry's state holds, or null.
export function heldOf(state) {
  const canvas = state && state.canvas
  return typeof canvas === "string" && canvas !== "" && canvas !== "daily" ? canvas : null
}

// Keeps `canvas` (a thread's id, or null) in the current history
// entry's state, beside what LiveView keeps there, the address untouched.
function hold(canvas) {
  const state = {...(history.state || {})}
  if (canvas) state.canvas = canvas
  else delete state.canvas
  history.replaceState(state, "")
}

const ShellPage = {
  mounted() {
    const held = heldOf(history.state)

    // The system's light or dark, as it moves while the page is open: the
    // shell tells its canvases where the person left the choice to it.
    const metas = [...(globalThis.document?.querySelectorAll?.('meta[name="theme-color"][media]') ?? [])]
    const grounds = new Map(metas.map((meta) => [meta, meta.content]))
    this.handleEvent("theme", ({theme}) => themeColors(metas, theme, grounds))

    this._light = window.matchMedia?.("(prefers-color-scheme: light)")
    this._onScheme = (e) => this.pushEvent("scheme", {scheme: e.matches ? "light" : "dark"})
    this._light?.addEventListener("change", this._onScheme)

    // Each `navigate` of the shell's names its number (`move`), which the
    // hook keeps, one it does not follow too, and hands back with each
    // address it reports (`seen`). A hook's handler hears every
    // `phx:navigate` on the window, LiveView's own report of an address
    // (`href`, no `to`) too, which moves nothing. The address the shell
    // sends the page to is kept until the page's address next changes
    // (`_going`).
    this._seen = 0
    this.handleEvent("navigate", ({to, replace, move, left}) => {
      if (Number.isInteger(move)) this._seen = move
      if (typeof to === "string" && to.startsWith("/") && !to.startsWith("//")) {
        if (typeof left === "string") history.replaceState({...(history.state || {}), left}, "")
        this._going = new URL(to, window.location.origin).href
        this.js().navigate(to, {replace: replace === true})
      }
    })

    this.handleEvent("download", ({url}) => {
      if (typeof url !== "string" || !url.startsWith("/") || url.startsWith("//")) return
      const link = document.createElement("a")
      link.href = url
      link.download = ""
      link.click()
    })

    // The named address is used once: the shell answers with the address
    // of the thread it shows, which takes its place in the history, so a
    // reconnect, a reload or Back does not open the app again.
    // `first`: the address the shell itself begins at, at this hook's
    // mount or the shell's rejoin, whose thread is the screen's first and
    // no move, and is handed only then: a thread's address the page moves
    // to later is handed as the address changes (`_onNavigate`), once,
    // never at a stop. A page's join, whatever its kind, is no beginning of
    // the shell's: the hook sits on the shell's own element, so a page
    // replaced under a shell that stays mounted neither mounts nor
    // reconnects it.
    const focus = (href, first) => {
      if (href !== this._at) {
        this._at = href
        this._reached = (this._reached || 0) + 1
      }
      const asked = focusOf(href, window.location.origin)
      if (asked)
        this.pushEvent("focus_named", asked, (reply) => {
          const desktop = reply && reply.desktop
          if (typeof desktop === "string" && desktop.startsWith("/") && !desktop.startsWith("//"))
            this.js().patch(desktop, {replace: true})
        })
      const ask = shellAsk(href, window.location.origin)
      if (ask) this.pushEvent("shell_key", ask)
      const thread = first && threadOf(href, window.location.origin)
      if (thread) this.pushEvent("switch_canvas", {canvas: thread, first: true, seen: this._seen})
      const share = visitOf(href, window.location.origin)
      if (share) openVisit(share)
    }

    // A visit's address is used once, as a named one is: the shell's answer
    // names the address of the thread it shows, which takes its place, so
    // a reload opens nothing and the next press of the same link is a move
    // to it again. A navigation stops twice at its address (the move's
    // stop, then the new page's join's), so a visit is not handed again
    // while the shell has not answered it. The answer is its own
    // navigation's alone: one that comes after the page reached another
    // address (`_reached` moved on) is dropped, so it neither replaces a
    // newer address nor lets a newer visit be handed twice.
    const openVisit = (share) => {
      if (share === this._opening) return
      this._opening = share
      const reached = this._reached
      this.pushEvent("open_visit", {share}, (reply) => {
        if (reached !== this._reached) return
        this._opening = undefined
        const desktop = reply && reply.desktop
        if (typeof desktop === "string" && desktop.startsWith("/") && !desktop.startsWith("//"))
          this.js().patch(desktop, {replace: true})
      })
    }

    const shown = (href) => {
      let url
      try {
        url = new URL(href, window.location.origin)
      } catch {
        return
      }
      if (url.pathname !== this._path) {
        this._path = url.pathname
        this.pushEvent("page_shown", {path: url.pathname})
      }
    }

    // The thread the shell told it last, kept in the entry the page is at;
    // nothing before the shell has told it one.
    this.handleEvent("thread_shown", ({canvas}) => {
      this._canvas = typeof canvas === "string" && canvas !== "" ? canvas : null
      hold(this._canvas)
    })

    // The thread the entry held, handed to the shell beginning on an
    // address that names none.
    this._handBack = (thread) => {
      if (thread && !threadOf(window.location.href, window.location.origin))
        this.pushEvent("switch_canvas", {canvas: thread, first: true, held: true, seen: this._seen})
    }

    // A move names where the page went. A join's stop (`initial`) is the
    // page's own address now: LiveView replays the stop its first join made,
    // with that join's address, each time the view joins again after a
    // reconnect, and the named address that join was at is long replaced.
    this._onMoved = (event) => {
      const detail = event.detail || {}
      const href = (detail.kind !== "initial" && detail.to) || window.location.href
      if (this._canvas !== undefined) hold(this._canvas)
      shown(href)
      focus(href, false)
    }
    window.addEventListener("phx:page-loading-stop", this._onMoved)

    // The page's address changed: a navigation committed, or Back or
    // Forward, LiveView's `phx:navigate` naming the address (`href`). A
    // navigation superseded before it committed changes no address, so the
    // one that commits at the address the shell sent the page to, and is no
    // Back or Forward, is the shell's own. The shell's own `navigate` push
    // reaches the window under the same name, naming where to go (`to`),
    // not where the page is: it is no address. The path is told before the
    // thread, so the shell reads a thread's address with no page over it.
    this._onNavigate = (event) => {
      const detail = event.detail || {}
      if (typeof detail.href !== "string") return
      const href = new URL(detail.href, window.location.origin).href
      const own = detail.pop !== true && href === this._going
      this._going = undefined
      shown(href)
      const left = detail.pop === true && desktopUrl(href, window.location.origin) && history.state?.left
      const thread = !own && (threadOf(href, window.location.origin) || left)
      if (thread) this.pushEvent("switch_canvas", {canvas: thread, seen: this._seen})
    }
    window.addEventListener("phx:navigate", this._onNavigate)
    shown(window.location.href)
    focus(window.location.href, true)
    this._handBack(held)

    // The shell joined again after a reconnect, a new view with no thread
    // it came from, no window open and no address told: the address it
    // begins at is its first again, or the thread the entry held when the
    // socket dropped, and a visit's address is handed to it once more.
    this._begun = () => {
      this._path = undefined
      this._seen = 0
      this._going = undefined
      shown(window.location.href)
      const thread = threadOf(window.location.href, window.location.origin)
      if (thread) this.pushEvent("switch_canvas", {canvas: thread, first: true, seen: 0})
      this._opening = undefined
      const share = visitOf(window.location.href, window.location.origin)
      if (share) openVisit(share)
      this._handBack(this._held)
    }

    this._onKey = (event) => {
      if (!desktopKey(event)) return
      const frame = event.key === "Escape" && this.el.dataset && this.el.dataset.frame
      this.pushEvent("keynav", frame ? {key: event.key, frame} : {key: event.key})
    }
    window.addEventListener("keydown", this._onKey)
  },

  disconnected() {
    this._held = heldOf(history.state)
  },

  reconnected() {
    if (this._begun) this._begun()
  },

  destroyed() {
    this._light?.removeEventListener("change", this._onScheme)
    if (this._onMoved) window.removeEventListener("phx:page-loading-stop", this._onMoved)
    if (this._onNavigate) window.removeEventListener("phx:navigate", this._onNavigate)
    if (this._onKey) window.removeEventListener("keydown", this._onKey)
  }
}

export default ShellPage
