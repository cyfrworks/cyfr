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
//   (focusing the message box, copying) as `{pane, from, intents}`, `from` the
//   thread they were asked on; a navigate is
//   never pushed, since the panel offers it as a link. LiveView dispatches
//   a pushed event to every hook on the page, so a pane acts only on a
//   payload whose `pane` names its own DOM id.
// - A thread Aqua's turn shows and a page it opens are intents that would
//   move the person's screen: each is answered `aqua_shows` only while the
//   person is there to see it (`there`), and otherwise let go: the thread
//   is in the strip and the page a link under the chat.
// - `aqua:held_send` is the send the server holds while the athanor is being
//   prepared, as `{pane, envelope}` — `envelope` null once it went or was
//   dropped. It is kept in sessionStorage under this pane's id, and offered
//   back as `restore_draft` when the pane mounts, so a reload mid-wait
//   retries the same send under the same identity.

import {postureFor} from "../canvas/geometry.js"
import {isMac} from "../platform.js"
import {clear, visible} from "./cover.js"

// A tincture before the person on the desktop: one filling it, or a window
// or a tile of the thread shown.
const TINCTURE =
  '#shell-page[data-frame], [data-canvas-active][data-canvas-shown="true"]:not([data-canvas-minimised="true"])'

// Whether the person is at the pane `el`'s thread with nothing over it and
// nothing unsent: the pane drawn, in a page their browser shows, its message
// box with no words and no files, and no page, prompt, window or tincture
// open. In the hand the messages cover the canvas, its tinctures with it.
export function there(el) {
  if (document.visibilityState === "hidden" || !visible(el) || !clear()) return false
  if (postureFor(window.innerWidth) !== "hand" && document.querySelector(TINCTURE)) return false
  const words = el.querySelector("textarea[name='message']")?.value || ""
  const files = el.querySelector("input[data-phx-active-refs]")?.getAttribute("data-phx-active-refs") || ""
  return words.trim() === "" && files === ""
}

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

    this.handleEvent("aqua:intents", ({pane, from, intents}) => {
      if (pane !== this.el.id || !Array.isArray(intents)) return
      for (const intent of intents) {
        try {
          this._dispatchIntent(intent, from)
        } catch (err) {
          console.warn("[Aqua] intent dispatch failed", intent, err)
        }
      }
    })
  },

  _dispatchIntent(intent, from) {
    if (!intent || typeof intent.kind !== "string") return
    switch (intent.kind) {
      case "overlay_focus_input":
      case "overlay_open": {
        const ta = this.el.querySelector("textarea[name='message']")
        if (ta) ta.focus()
        break
      }
      case "overlay_close":
        break
      case "thread_show":
      case "page_open":
        if (there(this.el)) this.pushEventTo(this.el, "aqua_shows", {...intent, from})
        break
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
    if (this._onKeyDown) {
      this.el.removeEventListener("keydown", this._onKeyDown)
    }
  }
}

export default Thread
