// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A tincture dragged within this page onto a chat. The shell marks a
// tincture the person may drag (`draggable="true"` and
// `data-share-tincture`, its reference). A drag begun on one marks this
// page's drag with that reference, put under its own type, and the drag's
// end, dropped or cancelled, clears the mark (`markDrags`). A chat's view
// takes a drop through `ShareDrop` only while the mark stands and names the
// reference dropped: the same type and data from outside the page, from
// another window or after a cancelled drag push nothing. The server reads
// the reference among the person's own tinctures again and opens the
// sharing sheet; a drop shares nothing.

export const TINCTURE_TYPE = "application/x-cyfr-tincture"

// The reference this page's own drag carries, while it lasts.
let mark = null

export function markDrags(doc) {
  doc.addEventListener("dragstart", (event) => {
    const source = event.target?.closest?.("[data-share-tincture]")
    mark = source ? source.dataset.shareTincture || null : null
    if (mark) {
      event.dataTransfer.setData(TINCTURE_TYPE, mark)
      event.dataTransfer.effectAllowed = "copy"
    }
  })
  doc.addEventListener("dragend", () => {
    mark = null
  })
}

function carries(event) {
  return Array.from(event.dataTransfer?.types || []).includes(TINCTURE_TYPE)
}

export const ShareDrop = {
  mounted() {
    this.el.addEventListener("dragover", (event) => {
      if (!mark || !carries(event)) return
      event.preventDefault()
      event.dataTransfer.dropEffect = "copy"
    })
    this.el.addEventListener("drop", (event) => {
      const reference = mark
      if (!reference || !carries(event) || event.dataTransfer.getData(TINCTURE_TYPE) !== reference) return
      event.preventDefault()
      mark = null
      this.pushEvent("share_drop", {tincture: reference})
    })
  }
}

export default ShareDrop
