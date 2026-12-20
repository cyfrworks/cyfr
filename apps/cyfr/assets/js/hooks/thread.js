// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Thread pane hook — keyboard shortcuts and server-pushed intents.
//
// Mounted on a pane's root <section>, the pane inside the person's own
// Aqua panel. Everything here is scoped to this pane:
//
// - Cmd+. (Ctrl+. elsewhere) halts the running turn of the pane that has
//   focus. The listener sits on the pane, not the window; the section
//   carries tabindex="-1" so a click anywhere inside it gives it focus and
//   the shortcut follows the pane the person last touched.
// - `aqua:intents` carries the intents parsed out of the assistant's reply
//   (copying text) as `{pane, intents}`; a navigate is never pushed, since
//   the panel offers it as a link, and none takes the focus, which is the
//   person's. LiveView dispatches
//   a pushed event to every hook on the page, so a pane acts only on a
//   payload whose `pane` names its own DOM id.
// - `aqua:held_send` is the send the server holds while the athanor is being
//   prepared, as `{pane, envelope}` — `envelope` null once it went or was
//   dropped. It is kept in sessionStorage under this pane's id, and offered
//   back as `restore_draft` when the pane mounts, so a reload mid-wait
//   retries the same send under the same identity.
// - `aqua:watch` (`{pane}`) follows each send of this pane: the first
//   press, key, paste or drop anywhere on the page after it, or the page
//   losing the focus (to a canvas app's frame, whose own events the page
//   never hears), is told once as `touched`, which carries nothing. The server takes the person to a
//   thread their message asked for only while none was told (the pane's
//   "Going where the person asked"), so this can only hold a move back.

// What counts as the person being at something since their send.
const TOUCHES = ["click", "keydown", "paste", "drop"]

import {isMac} from "../platform.js"

function isHaltShortcut(event) {
  const modifier = isMac ? event.metaKey : event.ctrlKey
  return modifier && !event.shiftKey && !event.altKey && event.key === "."
}

function heldSendKey(pane) {
  return `aqua:held-send:${pane}`
}

function readHeldSend(pane) {
  try {
    const raw = sessionStorage.getItem(heldSendKey(pane))
    const parsed = raw ? JSON.parse(raw) : null
    return parsed && typeof parsed === "object" ? parsed : null
  } catch (_err) {
    return null
  }
}

function writeHeldSend(pane, envelope) {
  try {
    if (envelope) sessionStorage.setItem(heldSendKey(pane), JSON.stringify(envelope))
    else sessionStorage.removeItem(heldSendKey(pane))
  } catch (_err) {
    // No storage (a private window, a full quota): the hold lives in the
    // socket alone and a reload asks the person to send again.
  }
}

const Thread = {
  mounted() {
    this.handleEvent("aqua:held_send", ({pane, envelope}) => {
      if (pane !== this.el.id) return
      writeHeldSend(this.el.id, envelope)
    })

    const held = readHeldSend(this.el.id)
    if (held) this.pushEventTo(this.el, "restore_draft", held)

    this._onKeyDown = (event) => {
      if (isHaltShortcut(event)) {
        event.preventDefault()
        this.pushEventTo(this.el, "stop", {})
      }
    }

    this.el.addEventListener("keydown", this._onKeyDown)

    this.handleEvent("aqua:watch", ({pane}) => {
      if (pane === this.el.id) this._watch()
    })

    this.handleEvent("aqua:intents", ({pane, intents}) => {
      if (pane !== this.el.id || !Array.isArray(intents)) return
      for (const intent of intents) {
        try {
          this._dispatchIntent(intent)
        } catch (err) {
          console.warn("[Aqua] intent dispatch failed", intent, err)
        }
      }
    })
  },

  // Watched afresh: the first touch after this is told, once.
  _watch() {
    this._unwatch()
    this._onTouch = () => {
      this._unwatch()
      this.pushEventTo(this.el, "touched", {})
    }
    for (const kind of TOUCHES) document.addEventListener(kind, this._onTouch, true)
    window.addEventListener("blur", this._onTouch)
  },

  _unwatch() {
    if (!this._onTouch) return
    for (const kind of TOUCHES) document.removeEventListener(kind, this._onTouch, true)
    window.removeEventListener("blur", this._onTouch)
    this._onTouch = null
  },

  _dispatchIntent(intent) {
    if (!intent || typeof intent.kind !== "string") return
    switch (intent.kind) {
      case "copy_clipboard":
        if (navigator.clipboard && typeof intent.text === "string") {
          navigator.clipboard.writeText(intent.text).catch(() => {
            // Permission denied or no clipboard API — silent no-op.
          })
        }
        break
      default:
        console.warn("[Aqua] unknown intent kind", intent)
    }
  },

  destroyed() {
    this._unwatch()
    if (this._onKeyDown) {
      this.el.removeEventListener("keydown", this._onKeyDown)
    }
  }
}

export default Thread
