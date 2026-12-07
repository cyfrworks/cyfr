// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Chat's sheet (PrismWeb.ChatOverlayLive, `#chat-sheet`): Escape pressed
// anywhere inside it, in a field, on a button or in the thread it shows,
// closes it and gives the focus back to Chat's button on the shelf, as its
// × does. LiveView's `phx-keydown` hears only a key whose target is the
// element carrying it, never one from inside, so the sheet listens itself.
// A key a control inside has already taken (its default prevented), or one
// typed while composing, stays there. Escape with the focus outside the
// sheet is not its own.

const ChatSheet = {
  mounted() {
    this.onKey = (event) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) return
      event.preventDefault()
      globalThis.document?.getElementById("chat-button")?.focus()
      this.pushEvent("close", {})
    }
    this.el.addEventListener("keydown", this.onKey)
  },

  destroyed() {
    this.el.removeEventListener("keydown", this.onKey)
  }
}

export default ChatSheet
