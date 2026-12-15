// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// An error stays until the person dismisses it: a refusal read too late is
// no answer. Any other flash fades after a few seconds, and is then
// dismissed the way a click on it dismisses it: by running its own phx-click, which names the
// message it shows and asks the server to clear it while that message is
// still the one shown. Removing the element alone would leave the
// server's flash set, so the same message put again would change nothing
// the server renders and never show a second time. A new message in the
// same place changes the click, and starts the fade again for it.
//
// A success ends the refusal before it: a new `info` runs the dismissal of
// an error that its group showed already, so a page never ends on a
// refusal of something that has since been done. An error that came with
// the success, or after it, stays. A new error ends the success before it
// the same way: the same success said again would otherwise change nothing
// here, and leave the error standing.
export const SHOWN_MS = 5000
export const FADE_MS = 500

const FlashAutoHide = {
  mounted() {
    this.start()
  },
  updated() {
    if (this.el.getAttribute("phx-click") !== this.click) this.start()
  },
  destroyed() {
    clearTimeout(this.timer)
  },
  start() {
    clearTimeout(this.timer)
    this.click = this.el.getAttribute("phx-click")
    this.el.style.opacity = ""
    if (this.el.getAttribute("data-kind") === "error") {
      this.el.shownFlash = this.click
      this.endShown("info")
      return
    }
    if (this.el.getAttribute("data-kind") === "info") {
      this.endShown("error")
      // Marked once this patch's hooks have run: an error drawn after it in
      // the same patch came with it, and does not end it.
      queueMicrotask(() => { this.el.shownFlash = this.click })
    }
    this.timer = setTimeout(() => {
      this.el.style.opacity = "0"
      this.timer = setTimeout(() => this.js().exec(this.click), FADE_MS)
    }, SHOWN_MS)
  },
  // The group's flash of `kind`, dismissed if it was shown before this
  // patch: its own hook marks what it showed, so one this same patch put
  // or changed is not marked yet, or is marked with what it showed before.
  endShown(kind) {
    const other = this.el.parentElement?.querySelector(`[data-kind="${kind}"]`)
    const click = other?.getAttribute("phx-click")
    if (click && other.shownFlash === click) this.js().exec(click)
  }
}

export default FlashAutoHide
