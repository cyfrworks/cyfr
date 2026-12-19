// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A tape that follows its newest line — but only while the person is
// reading the end of it. Someone scrolled up into the history stays where
// they are as lines stream in; scrolling back to within the band below
// re-engages the follow. The band is remembered on each scroll, since new
// content moves the bottom without firing one.
//
// A scroll that comes with a new size is the browser's, not the person's:
// when the window narrows, rows wrap taller and the browser moves the tape
// to hold the row it was on, and where anything measures the page as the
// window resizes, that scroll is told before the new size is. So the first
// scroll after a change of size leaves the follow as it was.
export const SCROLL_FOLLOW_BAND_PX = 50

const ScrollBottom = {
  _nearBottom() {
    const el = this.el
    return el.scrollHeight - el.scrollTop - el.clientHeight <= SCROLL_FOLLOW_BAND_PX
  },
  // Whether the tape's size is another than when last asked.
  _resized() {
    const {scrollHeight, clientHeight} = this.el
    const resized = scrollHeight !== this._content || clientHeight !== this._room
    this._content = scrollHeight
    this._room = clientHeight
    return resized
  },
  _follow() {
    if (this._following) this.el.scrollTop = this.el.scrollHeight
    this._resized()
  },
  mounted() {
    this._following = true
    this._onScroll = () => {
      if (!this._resized()) this._following = this._nearBottom()
    }
    this.el.addEventListener("scroll", this._onScroll, { passive: true })
    this.handleEvent("scroll:bottom", ({id}) => {
      if (this.el.id !== id) return
      this._following = true
      this._follow()
    })
    this.resizeObserver = new ResizeObserver(() => this._follow())
    this.resizeObserver.observe(this.el)
    for (const row of this.el.children) this.resizeObserver.observe(row)

    this.observer = new MutationObserver((records) => {
      for (const record of records) {
        if (record.target !== this.el) continue
        for (const row of record.removedNodes) {
          if (row.nodeType === Node.ELEMENT_NODE) this.resizeObserver.unobserve(row)
        }
        for (const row of record.addedNodes) {
          if (row.nodeType === Node.ELEMENT_NODE) this.resizeObserver.observe(row)
        }
      }
      this._follow()
    })
    this.observer.observe(this.el, { childList: true, subtree: true })
    this._follow()
  },
  updated() {
    this._follow()
  },
  destroyed() {
    if (this.observer) this.observer.disconnect()
    if (this.resizeObserver) this.resizeObserver.disconnect()
    if (this._onScroll) this.el.removeEventListener("scroll", this._onScroll)
  }
}

export default ScrollBottom
