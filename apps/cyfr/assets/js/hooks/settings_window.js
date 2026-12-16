// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Settings' window, on `#settings-overlay` (PrismWeb.Layouts), drawn while
// any of its pages is open. It covers all of Prism, so nothing under it
// takes the keyboard: Tab stays inside it (Phoenix.FocusWrap), a focus that
// lands under it all the same comes back, the keys the
// desktop hears on the page ask `settingsOpen` first (hooks/shell_page.js,
// canvas/windows.js, aqua_panel/index.js), and Escape presses its close. An
// Escape something over it or in it takes stays that one's: the open
// command palette, a dialog the browser shows modal, a program's terminal.

const WINDOW = "settings-overlay"
const PALETTE = "#command-palette"
const OVER = `dialog:modal, ${PALETTE}[data-open="true"]`

// Whether Settings covers the desktop.
export function settingsOpen() {
  return typeof document !== "undefined" && document.getElementById?.(WINDOW) != null
}

const SettingsWindow = {
  mounted() {
    this._onKey = (event) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) return
      if (document.querySelector(OVER) || event.target?.closest?.(".xterm")) return
      event.preventDefault()
      this.el.querySelector("#settings-close")?.click()
    }
    this._onFocus = (event) => {
      if (event.target?.closest?.(`#${WINDOW}, ${PALETTE}, dialog`)) return
      this.el.querySelector("a[href], button")?.focus()
    }
    window.addEventListener("keydown", this._onKey)
    document.addEventListener("focusin", this._onFocus)
  },

  destroyed() {
    window.removeEventListener("keydown", this._onKey)
    document.removeEventListener("focusin", this._onFocus)
  }
}

export default SettingsWindow
