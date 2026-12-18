// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The door's popover (`#shell-door`, PrismWeb.ShellLive.Door). A button
// opens it by naming it as its `popovertarget`; the palette's "Tinctures"
// asks here (`show_door`). Each time it opens the keyboard is in its
// search and the shell is told (`door_shown`), which reads what is marked
// New again; when it closes what was typed there is forgotten, on the
// page and in the shell (`door_search`), so it opens whole the next time.

const Door = {
  mounted() {
    this.handleEvent("show_door", () => this.el.showPopover())
    this._onToggle = (event) => {
      const field = this.el.querySelector("input")
      if (!field) return
      if (event.newState === "open") {
        field.focus()
        this.pushEvent("door_shown", {})
      } else if (field.value !== "") {
        field.value = ""
        this.pushEvent("door_search", {query: ""})
      }
    }
    this.el.addEventListener("toggle", this._onToggle)
  },

  destroyed() {
    if (this._onToggle) this.el.removeEventListener("toggle", this._onToggle)
  }
}

export default Door
