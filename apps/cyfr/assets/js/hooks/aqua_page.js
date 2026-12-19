// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Aqua's page (`PrismWeb.AquaLive`, on `#aqua-page`), for the two things
// only the browser knows.
//
// An address that names the list of programs and keys (`#aqua-programs`,
// `#aqua-keys`) opens it: the list is folded once something is connected,
// and the server never sees an address's fragment. The page is told
// (`connect_open`), and what was named is brought into view once drawn.
//
// A key's field that changed says so (`key_touched`, with the key's
// provider and nothing typed), so the refusal under it goes when the
// field changes and at no other time: the browser keeps the value, and
// the page never hears it.
export const NAMED = ["#aqua-programs", "#aqua-keys"]

export function names(hash) {
  return NAMED.includes(hash)
}

const AquaPage = {
  mounted() {
    this.onHash = () => this.open()
    this.onInput = (event) => {
      const provider = event.target?.dataset?.keyProvider
      if (provider) this.pushEvent("key_touched", {provider})
    }
    this.window().addEventListener("hashchange", this.onHash)
    this.el.addEventListener("input", this.onInput)
    this.open()
  },
  destroyed() {
    this.window().removeEventListener("hashchange", this.onHash)
    this.el.removeEventListener("input", this.onInput)
  },
  // The page's own window; a test hands the hook its own (`win`).
  window() {
    return this.win || globalThis.window
  },
  open() {
    const hash = this.window().location.hash
    if (!names(hash)) return
    this.pushEvent("connect_open", {}, () => {
      this.el.querySelector(hash)?.scrollIntoView({block: "start"})
    })
  }
}

export default AquaPage
