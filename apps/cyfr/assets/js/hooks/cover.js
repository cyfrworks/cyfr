// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What stands over the desktop and holds the keyboard while it does:
// Settings (hooks/settings_window.js), by `hold`: Escape closes it and
// nothing beneath it, a focus that lands elsewhere comes back, and Tab
// goes round inside (Phoenix.FocusWrap, on the element). The keys the
// desktop and the canvas hear on the page ask
// `covered` first (hooks/shell_page.js, canvas/windows.js).

const SETTINGS = "settings-overlay"
const PALETTE = "#command-palette"
// The walkthrough's card, which stands over Settings too and may hold the
// focus itself, not its buttons alone.
const WALKTHROUGH = "#walkthrough-card"
const OVER = `dialog:modal, ${PALETTE}[data-open="true"]`

const byId = (id) => (typeof document !== "undefined" && document.getElementById?.(id)) || null

// Whether Settings covers the desktop.
export function settingsOpen() {
  return byId(SETTINGS) !== null
}

// Whether anything holds the desktop's keys.
export function covered() {
  return settingsOpen()
}

// Whether nothing stands over the desktop: no page of Settings, no prompt,
// set-up window, menu, large picture, palette or card of New's.
const ANYTHING = `${OVER}, :popover-open, #shell-large-view, #aqua-strip-people`
export function clear() {
  return !settingsOpen() && document.querySelector(ANYTHING) === null
}

// Whether an element is before the person: drawn, not made invisible, and in
// no folded part, which keeps its box all the same.
export const visible = (node) => node.checkVisibility({visibilityProperty: true})

// What Tab reaches inside an element: its links and controls that are
// visible, the line that folds a part among them, without the sentinels a
// focus wrap keeps at its ends.
const TABBABLE =
  'a[href], button:not([disabled]), input:not([disabled]):not([type="hidden"]), select:not([disabled]), ' +
  'textarea:not([disabled]), summary, [tabindex]:not([tabindex="-1"])'
const tabbable = (root) =>
  Array.from(root.querySelectorAll(TABBABLE)).filter((node) => visible(node) && node.getAttribute?.("aria-hidden") !== "true")

// The keyboard held by `el` while `open` says so, until the function it
// answers is called. `first` is what a focus that strayed comes back to. An
// Escape something over it or in it takes stays that one's: the open
// command palette, a dialog the browser shows modal, a program's terminal.
// `beside` selects what is drawn over `el` from outside it (the dock's word
// of what waits): Tab goes from the last control of `el` on to those and
// round to its first, Shift+Tab the other way, and a focus there stays.
// A hold whose element has left the page lets go by itself at the next key
// or focus and takes neither: a move between Settings' pages draws the
// window anew, and the one before it must not answer for it.
export function hold(el, {open, first, close, beside = null}) {
  const gone = () => {
    if (el.isConnected !== false) return false
    release()
    return true
  }
  const outside = () => (beside ? Array.from(document.querySelectorAll(beside)).filter(visible) : [])
  const onTab = (event) => {
    if (gone()) return
    if (event.key !== "Tab" || event.defaultPrevented || event.altKey || event.ctrlKey || event.metaKey || !open()) return
    if (document.querySelector(OVER)) return
    const out = outside()
    if (out.length === 0) return
    const within = tabbable(el)
    const at = document.activeElement
    const step = event.shiftKey ? -1 : 1
    const i = out.indexOf(at)
    let to = null
    if (i !== -1) to = out[i + step] || (step === 1 ? within[0] : within.at(-1))
    else if (step === 1 && at === within.at(-1)) to = out[0]
    else if (step === -1 && at === within[0]) to = out.at(-1)
    if (!to) return
    event.preventDefault()
    to.focus()
  }
  const onKey = (event) => {
    if (gone()) return
    if (event.key !== "Escape" || event.defaultPrevented || event.isComposing || !open()) return
    if (document.querySelector(OVER) || event.target?.closest?.(".xterm")) return
    event.preventDefault()
    close()
  }
  const onFocus = (event) => {
    if (gone()) return
    if (!open() || event.target?.closest?.(`#${el.id}, ${PALETTE}, dialog, ${WALKTHROUGH}`)) return
    if (beside && outside().includes(event.target)) return
    el.querySelector(first)?.focus()
  }
  function release() {
    window.removeEventListener("keydown", onKey)
    window.removeEventListener("keydown", onTab)
    document.removeEventListener("focusin", onFocus)
  }
  window.addEventListener("keydown", onKey)
  window.addEventListener("keydown", onTab)
  document.addEventListener("focusin", onFocus)
  return release
}
