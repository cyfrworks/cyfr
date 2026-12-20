// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Settings' scroller (`#settings-main`, PrismWeb.Layouts), the one every
// page of Settings scrolls in. What the person is at stays where it is on
// their screen when the page changes by itself: a check that starts or
// ends, an install on another screen, a list that arrives.
//
// What they are at is the focused field, or the control the keyboard
// focused; else what is under the pointer, or under the last touch; else
// the focused element. Its place in the scroller's content is kept as they
// move, press, focus and scroll. A change of the page that moves it, and
// that is not theirs, moves the scroll by as much, before the screen is
// drawn again: a MutationObserver's callback runs before the next frame.
//
// Theirs is a change made in the same task as their click, key or typing
// (a disclosure, a client-side command), or LiveView's reply to an event of
// theirs, which takes the event's `phx-*-loading` class off: their own
// press that opens something above is never fought, and their own scroll
// moves nothing in the content.
//
// The browser's own anchoring is off on this scroller (its class): Chrome
// and Firefox hold the element at the scroller's top edge, and only for a
// change wholly scrolled out above it, never at the top of the page; left
// on, it would answer the same change as this one does, and the two
// together would move the page by twice the change. Safari has none.
//
// Where the scroller cannot give way (at its top, with what stands above
// shrinking), what stands above keeps its room instead: a program's row
// keeps the room of its earlier reason while a check runs.
//
// It reads the page's layout and nothing else: no field's value or text is
// kept or sent, and nothing is pushed to the server. Moving the scroll
// leaves an open native list of a select open, in Chrome and in the app.

const LOADING = /\bphx-[a-z-]+-loading\b/

// A field the person types or chooses in.
const FIELD = "input, select, textarea, [contenteditable]"

const HoldStill = {
  mounted() {
    this.held = null
    this.pointer = null
    this.own = false
    this.on = []
    const listen = (target, type, handler, options) => {
      target.addEventListener(type, handler, options)
      this.on.push(() => target.removeEventListener(type, handler, options))
    }

    const point = (event) => {
      this.pointer = {x: event.clientX, y: event.clientY}
      this.soon()
    }
    listen(this.el, "pointermove", point, {passive: true})
    listen(this.el, "pointerdown", point, {passive: true})
    listen(this.el, "pointerleave", (event) => {
      if (event.pointerType === "mouse") this.pointer = null
      this.soon()
    })
    listen(this.el, "focusin", () => this.mark())
    listen(this.el, "focusout", () => this.soon())
    listen(this.el, "scroll", () => this.mark(), {passive: true})

    // The person's own act: what changes in this task is theirs. Captured,
    // so it is known before any handler of the page's runs.
    const theirs = () => {
      this.own = true
      clearTimeout(this.ownEnds)
      this.ownEnds = setTimeout(() => (this.own = false), 0)
    }
    for (const type of ["click", "keydown", "input", "change"]) listen(this.el, type, theirs, true)

    this.watch = new MutationObserver((records) => this.patched(records))
    this.watch.observe(this.el, {
      subtree: true,
      childList: true,
      characterData: true,
      attributes: true,
      attributeOldValue: true
    })
    // A window of another size is the person's: what they are at is read
    // again where it now stands.
    if (typeof ResizeObserver === "function") {
      this.sized = new ResizeObserver(() => this.mark())
      this.sized.observe(this.el)
    }
    this.mark()
  },

  destroyed() {
    for (const off of this.on) off()
    this.watch?.disconnect()
    this.sized?.disconnect()
    clearTimeout(this.ownEnds)
    if (this.frame) cancelAnimationFrame(this.frame)
  },

  // Read again at the next frame: a pointer moves many times a frame.
  soon() {
    if (this.frame) return
    this.frame = requestAnimationFrame(() => {
      this.frame = null
      this.mark()
    })
  },

  // What the person is at, where it stands in the content, and the scroll
  // it was read at.
  mark() {
    const at = this.at()
    this.held = at ? {el: at, top: this.top(at), scroll: this.el.scrollTop} : null
  },

  // Never one in a window over the page (a <dialog>): the scroll does not
  // move it, so moving the scroll could not hold it.
  at() {
    const doc = this.el.ownerDocument
    const focused = doc.activeElement
    const inside = (node) =>
      node && node !== this.el && this.el.contains(node) && !node.closest("dialog[open]")
    if (inside(focused) && (focused.matches(FIELD) || focused.matches(":focus-visible"))) return focused
    if (this.pointer) {
      const under = doc.elementFromPoint(this.pointer.x, this.pointer.y)
      if (inside(under)) return under
    }
    return inside(focused) ? focused : null
  },

  // An element's top in the scroller's content: the person's own scroll
  // leaves it as it is, a change above it does not.
  top(node) {
    return node.getBoundingClientRect().top - this.el.getBoundingClientRect().top + this.el.scrollTop
  },

  // One gone, or hidden, is read again at the next frame: its box no
  // longer says where it stood. A scroll since it was read, by the person
  // or by the page's own code (a `scrollIntoView` after a reply), is where
  // they meant the page to stand, and is kept; a scroll the browser
  // clamped, as the content under it grew shorter, is no one's. The move
  // is made from the scroll it was read at, so a clamp is not counted
  // twice.
  patched(records) {
    const held = this.held
    if (!held || !held.el.isConnected || held.el.getClientRects().length === 0) return this.soon()
    const moved = this.top(held.el) - held.top
    if (moved !== 0 && !this.scrolled(held) && !this.own && !records.some(answered))
      this.el.scrollTop = held.scroll + moved
    this.held = {el: held.el, top: this.top(held.el), scroll: this.el.scrollTop}
  },

  scrolled(held) {
    const now = this.el.scrollTop
    const end = this.el.scrollHeight - this.el.clientHeight
    const clamped = now < held.scroll && now >= end - 1
    return Math.abs(now - held.scroll) > 1 && !clamped
  }
}

// LiveView's reply to an event of the person's: the event's loading class
// taken off the element it was pushed from.
function answered(record) {
  return (
    record.type === "attributes" &&
    record.attributeName === "class" &&
    LOADING.test(record.oldValue || "") &&
    !LOADING.test(record.target.getAttribute?.("class") || "")
  )
}

export default HoldStill
