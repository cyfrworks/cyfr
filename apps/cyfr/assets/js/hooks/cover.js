// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What stands over the desktop and holds the keyboard while it does:
// Settings (hooks/settings_window.js) and the list of threads
// (js/aqua_panel/), People alone among it. Each holds it the same way
// (`hold`): Escape closes it and nothing beneath it, a focus that lands
// elsewhere comes back, and Tab goes round inside (Phoenix.FocusWrap, on
// the element). The keys the desktop and the canvas hear on the page ask
// `covered` first (hooks/shell_page.js, canvas/windows.js).

const SETTINGS = "settings-overlay"
const PALETTE = "#command-palette"
const OVER = `dialog:modal, ${PALETTE}[data-open="true"]`

const byId = (id) => (typeof document !== "undefined" && document.getElementById?.(id)) || null

// Whether Settings covers the desktop.
export function settingsOpen() {
  return byId(SETTINGS) !== null
}

// Whether the list of threads is before the person, over the canvas or as
// the hand's sheet, and nothing of Settings over it.
export function listOpen() {
  if (settingsOpen() || byId("aqua-panel-root")?.dataset?.showing !== "list") return false
  return byId("aqua-panel-list")?.getClientRects().length > 0
}

export function covered() {
  return settingsOpen() || listOpen()
}

// The keyboard held by `el` while `open` says so, until the function it
// answers is called. `first` is what a focus that strayed comes back to. An
// Escape something over it or in it takes stays that one's: the open
// command palette, a dialog the browser shows modal, a program's terminal.
export function hold(el, {open, first, close}) {
  const onKey = (event) => {
    if (event.key !== "Escape" || event.defaultPrevented || event.isComposing || !open()) return
    if (document.querySelector(OVER) || event.target?.closest?.(".xterm")) return
    event.preventDefault()
    close()
  }
  const onFocus = (event) => {
    if (!open() || event.target?.closest?.(`#${el.id}, ${PALETTE}, dialog`)) return
    el.querySelector(first)?.focus()
  }
  window.addEventListener("keydown", onKey)
  document.addEventListener("focusin", onFocus)
  return () => {
    window.removeEventListener("keydown", onKey)
    document.removeEventListener("focusin", onFocus)
  }
}
