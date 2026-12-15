// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A page's sheet (`PrismWeb.CoreComponents.modal/1`) is a dialog shown
// modal: in the browser's top layer it stands over the shell's bars, and
// everything behind it is inert, so nothing there is pressable while it is
// open. Its Escape is the dialog's cancel, which the browser sends to the
// topmost modal dialog alone: it runs the sheet's own cancel (`data-cancel`,
// the server's to answer) and never closes the dialog behind the server's
// back, so a sheet that takes no close while it sends stays open and modal. Shown,
// the focus goes to the sheet's first control: the browser's own choice
// would be the focus wrap's first guard, which hands it to the last.
//
// The drawer (`PrismWeb.Layouts.drawer/1`) is a sheet every page keeps
// closed (`data-closed`): `cyfr:open-sheet` on it shows it as above, and
// `cyfr:close-sheet` closes it, the browser giving the focus back to what
// had it.
export const CONTROLS =
  "a[href], button:not([disabled]), input:not([disabled]):not([type=hidden]), " +
  "select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex='-1'])"

function show(el) {
  if (el.open) return
  el.showModal()
  el.querySelector("[data-sheet]")?.querySelector(CONTROLS)?.focus()
}

const Sheet = {
  mounted() {
    this.el.addEventListener("cancel", (event) => {
      event.preventDefault()
      const cancel = this.el.getAttribute("data-cancel")
      if (cancel) this.js().exec(cancel)
    })
    this.el.addEventListener("cyfr:open-sheet", () => show(this.el))
    this.el.addEventListener("cyfr:close-sheet", () => this.el.close())
    if (!this.el.hasAttribute("data-closed")) show(this.el)
  }
}

export default Sheet
