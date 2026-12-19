// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Settings' window, on `#settings-overlay` (PrismWeb.Layouts), drawn while
// any of its pages is open. It covers all of Prism and holds the keyboard
// while it does (hooks/cover.js); Escape presses its close.
//
// The window holds the list of pages and the open page. At Settings' own
// address (`data-at="list"`) there is no page: where the window is wide
// enough to draw one beside the list, the first page of the list is opened
// in its place (the link the list names in `data-first`), as the window
// opens, as it changes, and as it grows wide: the move takes the place of
// Settings' own address in the history, so the address a person reloads
// or copies is the page they see, and Back leaves Settings, never lands
// on an address that moves them forward again. Where the window shows the
// list alone, a phone, it stays.

import {hold, settingsOpen} from "./cover.js"

const SettingsWindow = {
  mounted() {
    this._release = hold(this.el, {
      open: settingsOpen,
      first: "a[href], button",
      beside: "#canvas-dock-waits button, #canvas-dock-waits a, #walkthrough-card button",
      // The close as the page holds it now, never one kept from a draw before.
      close: () => document.getElementById("settings-close")?.click()
    })
    if (typeof ResizeObserver === "function") {
      this._sized = new ResizeObserver(() => this.first())
      this._sized.observe(this.el)
    }
    this.first()
  },

  updated() {
    this.first()
  },

  destroyed() {
    this._release()
    this._sized?.disconnect()
  },

  first() {
    const id = this.el.querySelector("#settings-list")?.dataset?.first
    const page = this.el.querySelector(".settings-page")
    if (!id || !page || !this.el.querySelector('[data-at="list"]')) return
    if (getComputedStyle(page).display === "none") return
    const link = document.getElementById(id)
    if (link && this._opened !== link.href) {
      this._opened = link.href
      this.js().navigate(link.href, {replace: true})
    }
  }
}

export default SettingsWindow
