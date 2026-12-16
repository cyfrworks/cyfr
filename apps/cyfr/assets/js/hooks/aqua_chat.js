// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Chat composer textarea hook: Aqua's box (ThreadPaneLive) and a shared
// chat's or a pair's box (SharedThreadLive's #shared-input).
//
// - Takes focus when it mounts — a pane opening, a thread switching, the
//   person's own Aqua panel opening — unless focus already sits inside a
//   dialog: the open panel owns focus, and the page's own pane mounting
//   beside it must not pull it back out.
// - Auto-grows from one row up to a max height (then scrolls).
// - Enter (no modifiers) submits the composer form.
// - Shift+Enter / Ctrl+Enter / Cmd+Enter insert a newline at the cursor.
// - Pasted files (typically screenshots from a clipboard manager) are injected
//   into the LiveView upload pipeline via a "track-uploads" CustomEvent on the
//   live_file_input; image files with auto-generated names get a timestamped
//   filename so multiple pastes don't collide.
// - `cyfr:capture`, a DOM event on this composer's textarea with
//   `{kind: "still" | "clip" | "cancel"}`, takes one still or one clip
//   (../capture.js) into the same upload; the person still sends the
//   draft. Prism draws no control for it, and the shipped app refuses the
//   devices. One runs at a time, and a cancel, this hook's end, the page
//   left and a live navigation each end it with nothing attached.
// - A draft is its writer's, for one thread, and it is what the box holds.
//   A box naming its writer (`data-author`, the person's id) and its
//   thread (`data-thread`) keeps what it holds in sessionStorage under
//   both, as the person types and whenever LiveView updates it: a send the
//   server takes empties the box and so the draft, and a refused one leaves
//   both. The box mounted again empty (the panel closed and reopened) puts
//   the draft back; a box whose thread changes in place (Aqua's pane
//   opening another thread), focused or not, takes that thread's draft or
//   nothing, its words left kept under the thread they were typed in.
//   Either way the server is told as an input event. A person never reads
//   a draft kept under another.
// - The files attached and not sent are the draft's too, kept in the page
//   under its key when the box goes and attached again by the box mounted
//   under it: storage holds no file, so a reload lets them go.

import {capture} from "../capture.js"

const FILE_EVENTS = ["input", "change", "track-uploads"]
const MAX_HEIGHT = 160 // px — keep in sync with the textarea's max-h-40 class

// The box's writer and thread as one storage key, or null when it names
// either not.
function draftKey(el) {
  const {author, thread} = el.dataset || {}
  return author && thread ? `aqua:draft:${author}:${thread}` : null
}

// No storage (a private window, a full quota) keeps no draft.
function readDraft(key) {
  try {
    return sessionStorage.getItem(key) || ""
  } catch (_err) {
    return ""
  }
}

function writeDraft(key, words) {
  try {
    if (words) sessionStorage.setItem(key, words)
    else sessionStorage.removeItem(key)
  } catch (_err) {
    // Kept nowhere: the box alone holds it.
  }
}

// The files of each draft whose box is gone, by the draft's key.
const keptFiles = new Map()

function focusHeldByDialog() {
  const active = document.activeElement
  return !!(active && active.closest && active.closest("[role='dialog']"))
}

const AquaChat = {
  _focus() {
    if (this.el.disabled) return
    if (focusHeldByDialog() && !this.el.closest("[role='dialog']")) return
    this.el.focus()
  },

  _resize() {
    const el = this.el
    // An empty box keeps its one row and draws no scrollbar: a browser
    // counts a wrapped placeholder ("Write to" a long name) in
    // scrollHeight, which would grow the box and push Send off a narrow
    // screen until a key is typed.
    if (el.value === "") {
      el.style.height = ""
      el.style.overflowY = "hidden"
      return
    }
    el.style.overflowY = ""
    el.style.height = "auto"
    el.style.height = Math.min(el.scrollHeight, MAX_HEIGHT) + "px"
    // Resetting height to "auto" loses scrollTop, so once we're past the max
    // height the view snaps back to the top line. Keep the caret in view: when
    // it's at the end of the text (the common case while typing/pasting), pin
    // to the bottom.
    if (el.scrollHeight > el.clientHeight && el.selectionEnd === el.value.length) {
      el.scrollTop = el.scrollHeight
    }
  },

  // This composer's own upload input: a page may hold more than one pane.
  _uploadInput() {
    const scope = this.el.form || this.el.closest("form") || document
    return scope.querySelector("input[data-phx-upload-ref]")
  },

  _attach(files) {
    this._uploadInput()?.dispatchEvent(
      new CustomEvent("track-uploads", {
        bubbles: true,
        detail: { files }
      })
    )
  },

  async _capture(kind) {
    if (this._capturing || this.el.disabled || !this._uploadInput()) return
    const capturing = new AbortController()
    this._capturing = capturing
    const file = await capture(kind, capturing.signal)
    if (this._capturing !== capturing) return
    this._capturing = null
    if (file) this._attach([file])
  },

  _endCapture() {
    this._capturing?.abort()
    this._capturing = null
  },

  // The files given to the upload input, by a pick or by `track-uploads`,
  // seen before LiveView takes them and empties the input.
  _noteFiles(event) {
    const files = event.type === "track-uploads" ? event.detail?.files : event.target?.files
    for (const file of files || []) this._files.add(file)
  },

  // Those LiveView still holds, neither sent nor removed: it numbers each
  // file (`_phxRef`) and names the numbers it holds on the input.
  _keepFiles() {
    const key = draftKey(this.el)
    if (!key || this._files.size === 0) return
    const held = (this._uploadInput()?.getAttribute("data-phx-active-refs") || "").split(",")
    const files = [...this._files].filter((file) => held.includes(file._phxRef))
    if (files.length > 0) keptFiles.set(key, files)
  },

  // Each as a new File: LiveView takes one it has numbered before for one
  // removed.
  _takeFiles() {
    const key = draftKey(this.el)
    const files = keptFiles.get(key)
    if (!files || !this._uploadInput()) return
    keptFiles.delete(key)
    this._attach(files.map((file) => new File([file], file.name, {type: file.type, lastModified: file.lastModified})))
  },

  // What the box holds is the draft of the writer and thread it names now.
  _keepDraft() {
    const key = draftKey(this.el)
    if (key) writeDraft(key, this.el.value)
  },

  // The box takes the draft of the writer and thread it names now, or
  // nothing, and tells the server when that changed what it holds.
  _takeDraft() {
    const key = draftKey(this.el)
    const draft = key ? readDraft(key) : ""
    if (this.el.value === draft) return
    this.el.value = draft
    this.el.dispatchEvent(new Event("input", {bubbles: true}))
  },

  mounted() {
    this._onInput = () => this._resize()
    this.el.addEventListener("input", this._onInput)
    this._draftKey = draftKey(this.el)
    this._onDraft = () => this._keepDraft()
    this.el.addEventListener("input", this._onDraft)
    if (this.el.value === "") this._takeDraft()
    else this._keepDraft()
    this._files = new Set()
    this._onFiles = (e) => this._noteFiles(e)
    this._form = this.el.form || this.el.closest("form")
    for (const name of FILE_EVENTS) this._form?.addEventListener(name, this._onFiles, true)
    this._takeFiles()
    this._resize()
    this._focus()

    this._onKeyDown = (e) => {
      if (e.key !== "Enter" || e.isComposing) return

      // Newline at the cursor for Shift/Ctrl/Cmd+Enter.
      if (e.shiftKey || e.ctrlKey || e.metaKey) {
        e.preventDefault()
        const el = this.el
        const start = el.selectionStart
        const end = el.selectionEnd
        el.value = el.value.slice(0, start) + "\n" + el.value.slice(end)
        el.selectionStart = el.selectionEnd = start + 1
        el.dispatchEvent(new Event("input", { bubbles: true }))
        return
      }

      // Plain Enter — submit (unless the box is empty).
      e.preventDefault()
      if (this.el.value.trim() === "") return
      const form = this.el.form || this.el.closest("form")
      if (!form) return
      form.requestSubmit()
    }
    this.el.addEventListener("keydown", this._onKeyDown)

    this._onPaste = (e) => {
      const items = e.clipboardData && e.clipboardData.items
      if (!items) return

      const files = []
      for (let i = 0; i < items.length; i++) {
        if (items[i].kind !== "file") continue
        const file = items[i].getAsFile()
        if (!file) continue

        if (file.type.startsWith("image/") && (!file.name || file.name === "image.png")) {
          const ext = file.type.split("/")[1] || "png"
          const ts = new Date().toISOString().replace(/[:.]/g, "-")
          files.push(new File([file], `screenshot-${ts}.${ext}`, { type: file.type }))
        } else {
          files.push(file)
        }
      }

      if (files.length === 0) return
      e.preventDefault()
      this._attach(files)
    }

    this.el.addEventListener("paste", this._onPaste)

    this._onCapture = (e) => {
      if (e.detail?.kind === "cancel") this._endCapture()
      else this._capture(e.detail?.kind)
    }
    this._onLeave = () => this._endCapture()
    this._onLoading = (e) => {
      if (["redirect", "patch"].includes(e.detail?.kind)) this._endCapture()
    }
    this.el.addEventListener("cyfr:capture", this._onCapture)
    window.addEventListener("pagehide", this._onLeave)
    window.addEventListener("phx:page-loading-start", this._onLoading)
  },

  updated() {
    // Re-fit after LiveView re-renders the textarea (e.g. cleared after send).
    const key = draftKey(this.el)
    if (key !== this._draftKey) {
      this._draftKey = key
      this._takeDraft()
    } else {
      this._keepDraft()
    }
    this._resize()
  },

  destroyed() {
    this._endCapture()
    this._keepFiles()
    for (const name of FILE_EVENTS) this._form?.removeEventListener(name, this._onFiles, true)
    if (this._onCapture) this.el.removeEventListener("cyfr:capture", this._onCapture)
    if (this._onLeave) window.removeEventListener("pagehide", this._onLeave)
    if (this._onLoading) window.removeEventListener("phx:page-loading-start", this._onLoading)
    if (this._onInput) this.el.removeEventListener("input", this._onInput)
    if (this._onDraft) this.el.removeEventListener("input", this._onDraft)
    if (this._onKeyDown) this.el.removeEventListener("keydown", this._onKeyDown)
    if (this._onPaste) this.el.removeEventListener("paste", this._onPaste)
  }
}

export default AquaChat