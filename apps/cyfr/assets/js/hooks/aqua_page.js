// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Aqua's page (`PrismWeb.AquaLive`, on `#aqua-page`), for the two things
// only the browser knows.
//
// An address that names a folded part opens it: the list of programs and
// keys (`#aqua-programs`, `#aqua-keys`), folded once something is
// connected, and Tool Permissions (`#aqua-permissions`). The server never
// sees an address's fragment, so the page is told, by the part's own event,
// and says once the part and what stands above it are drawn (`part_drawn`),
// when what was named is brought to the top.
//
// A key's field that changed says so (`key_touched`, with the key's
// provider and nothing typed), so the refusal under it goes when the
// field changes and at no other time: the browser keeps the value, and
// the page never hears it.
const OPENS = new Map([
  ["#aqua-programs", "connect_open"],
  ["#aqua-keys", "connect_open"],
  ["#aqua-permissions", "permissions_open"]
])

const MOVES = ["wheel", "touchstart", "pointerdown", "keydown"]

export function opens(hash) {
  return OPENS.get(hash)
}

const AquaPage = {
  mounted() {
    this.onHash = () => this.open()
    this.onInput = (event) => {
      const provider = event.target?.dataset?.keyProvider
      if (provider) this.pushEvent("key_touched", {provider})
    }
    this.onMove = () => { this.named = null }
    this.window().addEventListener("hashchange", this.onHash)
    for (const type of MOVES) this.window().addEventListener(type, this.onMove, {capture: true, passive: true})
    this.el.addEventListener("input", this.onInput)
    this.handleEvent("part_drawn", () => this.arrive())
    this.open()
  },
  destroyed() {
    this.window().removeEventListener("hashchange", this.onHash)
    for (const type of MOVES) this.window().removeEventListener(type, this.onMove, {capture: true})
    this.el.removeEventListener("input", this.onInput)
  },
  // The page's own window; a test hands the hook its own (`win`).
  window() {
    return this.win || globalThis.window
  },
  open() {
    const hash = this.window().location.hash
    const event = opens(hash)
    if (!event) return
    this.named = hash
    this.held = document.activeElement
    this.pushEvent(event, {})
  },
  // Once, as the part arrives, and never after the person moved the page or
  // something on it took the focus, a pack's sheet that asks to be read.
  arrive() {
    const hash = this.named
    this.named = null
    const at = document.activeElement
    if (!hash || (at !== this.held && this.el.contains(at))) return
    this.el.querySelector(hash)?.scrollIntoView({block: "start"})
  }
}

export default AquaPage
