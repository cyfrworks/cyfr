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
//
// Each move between pages draws the window anew, so the list's place is
// kept here: a page opens with the list where it stood and the open page's
// row in sight, and one opened by a press of its row has the focus there,
// so the next press and the next Tab both go on from that row.

import {hold, settingsOpen} from "./cover.js"

// The list's scroll, and whether the page now opening was pressed in it.
const list = {top: 0, pressed: false}

const SettingsWindow = {
  mounted() {
    this.place()
    this.follow()
    this._release = hold(this.el, {
      open: settingsOpen,
      first: "a[href], button",
      beside: "#canvas-dock-waits button, #canvas-dock-waits a, #walkthrough-card button, #page-updated a",
      // The close as the page holds it now, never one kept from a draw before.
      close: () => document.getElementById("settings-close")?.click()
    })
    if (typeof ResizeObserver === "function") {
      this._sized = new ResizeObserver(() => {
        this.place()
        this.first()
      })
      this._sized.observe(this.el)
    }
    this.first()
  },

  updated() {
    this.first()
  },

  destroyed() {
    this._gone = true
    this._release()
    this._sized?.disconnect()
  },

  // The list where it stood, then only as far as the open page's row needs.
  // A list not drawn, the phone's beside a page, is placed once it is.
  place() {
    const pages = this.el.querySelector("#settings-list-pages")
    if (!pages) return
    pages.scrollTop = list.top
    pages.querySelector('[aria-current="page"]')?.scrollIntoView({block: "nearest"})
  },

  follow() {
    const pages = this.el.querySelector("#settings-list-pages")
    if (!pages) return
    pages.addEventListener("scroll", () => { list.top = pages.scrollTop })
    pages.addEventListener("click", ({target}) => { list.pressed = target.closest("a[href]") !== null })
    if (list.pressed) pages.querySelector('[aria-current="page"]')?.focus({preventScroll: true})
    list.pressed = false
  },

  // Never while the page's hooks are still being mounted or updated: the
  // move ends the page's view, and LiveView never ends a hook it mounts
  // after that. The page's system layer is one, and left on the window it
  // would answer the next page's confirmation beside that page's own.
  first() {
    queueMicrotask(() => this._gone || this.open())
  },

  open() {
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
