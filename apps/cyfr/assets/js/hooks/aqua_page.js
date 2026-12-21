// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Aqua's page (`PrismWeb.AquaLive`, on `#aqua-page`), for the two things
// only the browser knows.
//
// An address that names a folded part opens it: the list of programs and
// keys (`#aqua-programs`, `#aqua-keys`), folded once something is
// connected, and Tool Permissions (`#aqua-permissions`). The server never
// sees an address's fragment, so the page is told, by the part's own event,
// and what was named is kept at the top while the page still draws itself
// and what stands above it, unless the person moves the page first.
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

export const KEPT_MS = 3000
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
    this.onMove = () => { this.until = 0 }
    this.window().addEventListener("hashchange", this.onHash)
    for (const type of MOVES) this.window().addEventListener(type, this.onMove, {capture: true, passive: true})
    this.el.addEventListener("input", this.onInput)
    this.open()
  },
  destroyed() {
    this.until = 0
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
    this.pushEvent(event, {}, () => {
      const kept = {}
      this.kept = kept
      this.until = performance.now() + KEPT_MS
      const keep = () => {
        if (this.kept !== kept || performance.now() > this.until) return
        this.el.querySelector(hash)?.scrollIntoView({block: "start"})
        requestAnimationFrame(keep)
      }
      keep()
    })
  }
}

export default AquaPage
