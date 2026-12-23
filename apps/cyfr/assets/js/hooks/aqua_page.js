// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Aqua's page (`PrismWeb.AquaLive`, on `#aqua-page`), for the things only
// the browser knows.
//
// An address that names a part of the page, or a press on a link to one,
// opens every fold around it and brings it to the top, at once and again as
// the page's reads are drawn (`part_drawn`), since a part may arrive with
// them. The press is followed itself: a second one leaves the address as it
// was, which says nothing.
//
// Tool Permissions says it was opened, however it was (`permissions_open`):
// the server draws it from the first of these on, and after a reconnect
// knows of none.
//
// A key's field that changed says so (`key_touched`, with the key's
// provider and nothing typed), so the refusal under it goes when the
// field changes and at no other time: the browser keeps the value, and
// the page never hears it.
const PERMISSIONS = "aqua-permissions"
const MOVES = ["wheel", "touchstart", "pointerdown", "keydown"]

const AquaPage = {
  mounted() {
    this.onHash = () => this.name(this.window().location.hash)
    this.onClick = (event) => {
      const link = event.target?.closest?.('a[href^="#"]')
      if (link) this.name(link.getAttribute("href"))
    }
    this.onInput = (event) => {
      const provider = event.target?.dataset?.keyProvider
      if (provider) this.pushEvent("key_touched", {provider})
    }
    this.onToggle = (event) => this.opened(event.target)
    this.onMove = () => { this.named = null }
    this.window().addEventListener("hashchange", this.onHash)
    for (const type of MOVES) this.window().addEventListener(type, this.onMove, {capture: true, passive: true})
    this.el.addEventListener("click", this.onClick)
    this.el.addEventListener("input", this.onInput)
    // A fold's toggle does not bubble.
    this.el.addEventListener("toggle", this.onToggle, {capture: true})
    this.handleEvent("part_drawn", () => this.show())
    this.onHash()
  },
  reconnected() {
    this.opened(document.getElementById(PERMISSIONS))
  },
  destroyed() {
    this.window().removeEventListener("hashchange", this.onHash)
    for (const type of MOVES) this.window().removeEventListener(type, this.onMove, {capture: true})
    this.el.removeEventListener("click", this.onClick)
    this.el.removeEventListener("input", this.onInput)
    this.el.removeEventListener("toggle", this.onToggle, {capture: true})
  },
  // The page's own window; a test hands the hook its own (`win`).
  window() {
    return this.win || globalThis.window
  },
  opened(fold) {
    if (fold?.id === PERMISSIONS && fold.open) this.pushEvent("permissions_open", {})
  },
  name(hash) {
    this.named = hash.slice(1)
    this.held = document.activeElement
    this.show()
  },
  // Never after the person moved the page or something on it took the focus,
  // a pack's sheet that asks to be read.
  show() {
    const part = this.named && document.getElementById(this.named)
    const at = document.activeElement
    if (!part || (at !== this.held && this.el.contains(at))) return
    for (let fold = part.closest("details"); fold; fold = fold.parentElement.closest("details")) fold.open = true
    part.scrollIntoView({block: "start"})
  }
}

export default AquaPage
