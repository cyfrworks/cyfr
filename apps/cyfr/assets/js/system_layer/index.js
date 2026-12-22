// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import {nextStop, tabOrder} from "./focus.js"
import {HOLD_MS, initial, transition} from "./state.js"
import {shownTime} from "../local_time.js"

/**
 * SystemLayer hook — the browser half of the layer Prism alone draws above
 * every frame (`PrismWeb.SystemLayer`). Registered as `Hooks.SystemLayer`
 * on the component's root, which carries `data-open` and `data-prompt-id`;
 * the prompt is the `<dialog>` inside it.
 *
 * A prompt is shown modal in the browser's top layer (`showModal()`) only
 * after the document has been asked to leave pointer lock and its
 * fullscreen exit has settled, so no frame's fullscreen covers it. While
 * it shows, a frame that takes fullscreen or pointer lock again is made to
 * leave them and the prompt is shown above it again. Focus moves into the
 * prompt and returns to where it was when the prompt closes; Tab and
 * Shift+Tab wrap inside it. Escape puts every prompt away, as its × does;
 * only the server closes a prompt. The dock's count of what waits
 * brings back what was put away: its press dispatches `cyfr:bring-back`,
 * which every layer's hook on the page hears on the window and hands to
 * its layer (`bring_back`). No frame hears it. What a layer put away is
 * kept for the tab: its root lists the records those cards ask about while
 * they wait (`data-away`), which the hook keeps in session storage
 * (`readAway`, `writeAway`) and hands to the layer each mount or reconnect
 * starts (`hold_away`), which puts them away again before anything shows;
 * a reply that comes after the connection was lost, or that the layer
 * refused, hands nothing over and changes nothing. A lost connection
 * first closes what shows. The tab keeps no entry a card selected.
 *
 * A change one layer asks for on a page that has another, listening one
 * (`data-listens`) is announced to that layer too, which draws the same
 * record (`data-record`). One card shows: while another layer of the page
 * shows the record, or keeps it put away, the listening one puts its own
 * away, whichever drew it first.
 *
 * A prompt that comes while the person types in a field of the page waits
 * until they pause (`TYPING_MS`), send the form or leave the field: opened
 * between two letters it would take the rest of their words, and the Enter
 * after them, from the field, and keep neither.
 *
 * A prompt's buttons and choices (`HELD`) hold as it is drawn, as the next
 * prompt in the queue takes its place, and as what it offers to press
 * changes (the root's `data-acts`), until `HOLD_MS` have passed
 * with no press on it (`state.js`): each is marked `aria-disabled` and drawn
 * dimmed meanwhile, marked again after every patch of the page, and a click
 * on one is dropped before LiveView hears it. A pointer, a key or a click
 * anywhere on the prompt meanwhile starts the hold again. A frame's request
 * raised by a person's press draws its card within moments, where the
 * second press of their double click lands: that press decides nothing.
 *
 * A page's patch may move the layer: LiveView moves a keyed element with
 * `insertBefore`, as it does when an element drawn before the layer comes
 * or goes. A moved dialog leaves the top layer and stays open as a plain
 * one, drawn where the page put it, scrolled with it and deaf to Escape.
 * While a prompt shows, the page's changes are watched, and a dialog
 * left open but no longer modal is closed, which shows it again as a
 * dialog that closed on its own is.
 *
 * While a modal prompt is open, from the step that leaves fullscreen until
 * it closes, every frame on the page is hidden (`visibility: hidden`, by a
 * stylesheet the layer owns) and `inert`, a frame added meanwhile too: it
 * cannot draw over the prompt, take its input or act on it. On a page that
 * is not fullscreen the frames are hidden at once; on one that is, once the
 * exit has settled and the frames have had a moment to see it
 * (`framesSee`), and only then is the prompt shown: a frame hidden before
 * it saw the exit keeps its fullscreen and takes it back, with no gesture,
 * as soon as it is shown again. A page may hold two layers (the page's and
 * the person's own panel's); the frames stay hidden while either has a
 * modal prompt open, and only the last prompt shown is drawn, the ones
 * beneath it again once it closes. When the last one closes the stylesheet goes, and
 * each frame keeps the `inert` its server and its bridge last gave it: the
 * layer removes only the `inert` it added and nobody wrote since.
 *
 * A frame's pointer lock is its own: no document can release a lock
 * another frame holds. Hiding a frame ends the lock in Chromium, but a
 * frame still holding its person's activation can take it again while
 * hidden. Escape always ends it, and focus stays in the prompt.
 *
 * The show and hide decisions are `state.js`'s and the tab order is
 * `focus.js`'s; this hook only performs their effects.
 *
 * A key's ceremony is never this page's: a passkey of the person's account
 * lives at the account pages of its directory. The same hook holds the hop
 * there and the return:
 *
 *   * The hop. A page asks the browser to go to the account pages with this
 *     CYFR's request in the fragment (`account:hop`, `{url}`), which an
 *     element with `data-account` takes: the browser goes there. The
 *     layer's own confirmation opens them in a new tab instead
 *     (`system_layer:hop`, `{layer, url}`), so the page that asked keeps
 *     its waiting change and repeats it once the record is confirmed.
 *   * The return. The account pages send the browser back to the sign-in
 *     page with the answer in the fragment, which no server receives. An
 *     element with `data-account="return"` reads it on mount, removes it
 *     from the address (`history.replaceState`) and hands it to its page
 *     (`account_answer`, `{answer}`), once. A confirmation answered there
 *     closes its tab when the page says it is done (`account:close`).
 *   * The setup and invitation pages, an element with `data-account`
 *     `"setup"` or `"invite"`, hand their page the setup token or the
 *     invitation code the address carries in its fragment
 *     (`account_token`, `{token}`), on mount, on every reconnect, since a
 *     new page process holds none, and whenever the fragment changes, as
 *     it does when another link is pasted into the tab, which loads no
 *     new page.
 *
 * A change that waits on a fresh confirmation repeats once its record is
 * confirmed. A typed value is never held by the server meanwhile: the
 * form keeps it, and the server asks the browser to submit that form
 * again (`system_layer:resubmit`, `{layer, form}`, the form's id). Every
 * form in a prompt is cleared when the prompt closes. A page's own form
 * that typed a credential, outside the prompt, is marked with the prompt
 * it asks under (`system_layer:mark`, `{layer, form, prompt}`), the mark
 * held here by form id, and every form so marked is cleared when that
 * prompt ends (`system_layer:clear`, `{layer, prompt, form}`) or when the
 * page reconnects,
 * since its waiting requests ended with the old page process. Keys typed
 * into a prompt stay in it: none drives the page behind it.
 */

const FOCUSABLE = "a[href], button, input, select, summary, textarea, [tabindex]"

// A prompt's buttons and choices, which hold as it is drawn; a link among
// them acts as a button does ("Confirm on this device").
const HELD = "button, a[href]"

// What counts as a press on a prompt while its buttons hold.
const PRESSES = ["pointerdown", "keydown", "click"]

// How long after a letter typed in the page a prompt that comes waits for
// the next one.
const TYPING_MS = 1000

// Every layer's root on the page, by its hook.
const layers = new Set()

// ---------------------------------------------------------------------------
// The frames, hidden while any layer on the page has a modal prompt open
// ---------------------------------------------------------------------------

// Every layer of the page with a modal prompt open; shared by every layer's
// hook. While one does, a stylesheet the layer owns hides every frame, and
// each frame is `inert`. A frame's own `inert` belongs to the server's
// render and to the frame's bridge (`hooks/iframe_bridge.js`, which makes a
// frozen frame inert), so the layer adds the attribute only where it is
// absent, and gives back only what it added: a write of `inert` by anyone
// else while the page is covered is the frame's latest state, kept as its
// state when the last layer closes.
const covering = new Set()
const added = new Set()
// The layers with a prompt drawn, in the order each was shown: the last is
// above the others.
const drawn = []
let coverStyle = null
let frameWatch = null

// Whether a layer in `state` covers the page: a prompt opening or shown.
export const covers = (state) => state.phase !== "hidden"

// How long after the page left fullscreen its frames are given to see it,
// beyond two of the page's animation frames: each sees it at its own next
// rendering.
export const FRAMES_SEE_MS = 100

/** Resolves once the page's frames have had their moment to see a fullscreen exit. */
export function framesSee(wait = FRAMES_SEE_MS) {
  const raf = globalThis.requestAnimationFrame
  const twice = typeof raf === "function" ? new Promise((resolve) => raf(() => raf(resolve))) : Promise.resolve()
  return twice.then(() => new Promise((resolve) => setTimeout(resolve, wait)))
}

/**
 * `layer` (a hook) covers the page, or no longer does. The first to cover
 * hides every frame and makes it inert, and watches the page for frames
 * added and for anyone else's writes of a frame's `inert`; the last to stop
 * removes the stylesheet and the `inert` it added and nobody has written
 * since.
 */
export function cover(layer, on, doc = globalThis.document) {
  if (on) {
    const first = covering.size === 0
    covering.add(layer)
    if (first && doc && typeof doc.querySelectorAll === "function") {
      hideFrames(doc)
      for (const frame of doc.querySelectorAll("iframe")) inertFrame(frame)
      watchFrames(doc)
    }
  } else if (covering.delete(layer) && covering.size === 0) {
    drawn.length = 0
    if (frameWatch) frameWatch.disconnect()
    frameWatch = null
    if (coverStyle && typeof coverStyle.remove === "function") coverStyle.remove()
    coverStyle = null
    for (const frame of added) frame.removeAttribute("inert")
    added.clear()
  } else if (drawn.includes(layer)) {
    drawn.splice(drawn.indexOf(layer), 1)
    hideBeneath()
  }
}

/**
 * `layer` (a hook) showed its prompt above every other: a page with two
 * layers draws the one prompt, the last shown, and the ones beneath again
 * as those above close. Two layers may each draw one record, the page's and
 * the one whose change asked for it.
 */
export function above(layer) {
  if (drawn.includes(layer)) drawn.splice(drawn.indexOf(layer), 1)
  drawn.push(layer)
  hideBeneath()
}

const FRAMES_HIDDEN = "iframe { visibility: hidden !important; }"

function hideBeneath() {
  if (!coverStyle) return
  const beneath = drawn.slice(0, -1).map((layer) => `#${layer.dialog.id} { visibility: hidden; }`)
  coverStyle.textContent = [FRAMES_HIDDEN, ...beneath].join(" ")
}

// The layer's own stylesheet, outside every frame and every dialog: no
// render of the server's touches it, and removing it gives each frame back
// whatever visibility its own attributes say.
function hideFrames(doc) {
  if (typeof doc.createElement !== "function") return
  const parent = doc.head || doc.documentElement
  if (!parent) return
  coverStyle = doc.createElement("style")
  coverStyle.setAttribute("data-system-layer-cover", "")
  coverStyle.textContent = FRAMES_HIDDEN
  parent.appendChild(coverStyle)
}

function inertFrame(frame) {
  if (frame.hasAttribute("inert")) return
  frame.setAttribute("inert", "")
  added.add(frame)
}

// A frame added while the page is covered is made inert as it arrives; a
// write of a frame's `inert` by anyone else is its latest state: inert, it
// is the writer's to keep; not, the layer makes it inert again and gives
// that back when the page is uncovered. The layer's own writes are taken
// off the queue as it makes them.
function watchFrames(doc) {
  const Observer = globalThis.MutationObserver
  if (!Observer || !doc.body) return
  frameWatch = new Observer((records) => {
    for (const record of records) {
      if (record.type === "attributes") {
        const frame = record.target
        if (!frame || frame.nodeName !== "IFRAME") continue
        if (frame.hasAttribute("inert")) added.delete(frame)
        else inertFrame(frame)
      } else {
        for (const node of record.addedNodes || []) {
          if (node.nodeName === "IFRAME") inertFrame(node)
          else if (node.querySelectorAll) for (const frame of node.querySelectorAll("iframe")) inertFrame(frame)
        }
      }
    }
    if (frameWatch) frameWatch.takeRecords()
  })
  frameWatch.observe(doc.body, {childList: true, subtree: true, attributes: true, attributeFilter: ["inert"]})
}

export default {
  mounted() {
    if (this.el.dataset.account) return this.mountAccount(this.el.dataset.account)

    this.handleLayerEvents()
    layers.add(this)
    this.gone = false
    this.layer = initial
    this.returnFocus = null
    this.dialog = this.el.querySelector("dialog")

    this.onCancel = (event) => {
      event.preventDefault()
      this.dispatch({type: "cancel"})
    }
    this.onClose = () => this.dispatch({type: "closed"})
    this.onKeydown = (event) => {
      if (event.key === "Tab") this.trap(event)
      // A key typed into a prompt is the prompt's alone.
      if (event.stopPropagation) event.stopPropagation()
    }
    // The dock's count pressed: what this layer put away comes back.
    this.onBringBack = () => this.pushEventTo(this.el, "bring_back", {})
    this.onEscalated = () => {
      const doc = globalThis.document
      if (doc.fullscreenElement || doc.pointerLockElement) this.dispatch({type: "escalated"})
    }
    // Heard before the press reaches its target: a click on a held button
    // goes no further, so LiveView's own listener never hears it.
    this.onPress = (event) => {
      const held = this.dispatch({type: "press"}).includes("hold")
      const target = event.target
      if (held && event.type === "click" && typeof target?.closest === "function" && target.closest(HELD)) {
        event.preventDefault()
        event.stopPropagation()
      }
    }

    this.typed = null
    this.onInput = (event) => {
      // Typing names what it did; a pick from a list or a tick does not.
      if (event.inputType) this.typed = {field: event.target, at: this.clock()}
    }
    this.onSubmit = () => {
      this.typed = null
    }
    globalThis.document.addEventListener("input", this.onInput, true)
    globalThis.document.addEventListener("submit", this.onSubmit, true)
    this.dialog.addEventListener("cancel", this.onCancel)
    this.dialog.addEventListener("close", this.onClose)
    this.dialog.addEventListener("keydown", this.onKeydown)
    for (const type of PRESSES) this.dialog.addEventListener(type, this.onPress, true)
    globalThis.document.addEventListener("fullscreenchange", this.onEscalated)
    globalThis.document.addEventListener("pointerlockchange", this.onEscalated)
    globalThis.addEventListener("cyfr:bring-back", this.onBringBack)

    localTimes(this.dialog)
    this.ticker = null
    this.holdTimer = null
    this.countdown()
    this.handAway()
  },

  // A lost connection ends the layer's process, and the new one draws
  // again what waits: what shows closes at once, and nothing is shown, nor
  // the tab's set rewritten, until the new layer has been handed what this
  // tab put away. A card drawn into a dialog left open would take presses
  // unheld, and the one shown after the hand-over opens afresh, held.
  disconnected() {
    if (this.el.dataset.account) return
    this.handing = true
    this.handover = null
    this.dispatch({type: "sync", open: false, promptId: null, acts: null})
  },

  updated() {
    if (this.el.dataset.account) return
    this.dialog = this.el.querySelector("dialog")
    localTimes(this.dialog)
    this.countdown()
    this.sync()
    // A patch drops the marks it did not render: a prompt still held is
    // marked again before anything can press it.
    if (this.layer.heldAt !== null) holdControls(this.dialog, true)
  },

  destroyed() {
    if (this.el.dataset.account) {
      if (this.onHash) globalThis.removeEventListener("hashchange", this.onHash)
      return
    }

    // A layer that goes covers nothing and does nothing more: its state
    // machine ends, and a fullscreen exit still settling finds it gone.
    this.gone = true
    layers.delete(this)
    this.stopCountdown()
    this.stopHold()
    clearTimeout(this.typingTimer)
    this.stopWatchingMoves()
    this.layer = {...initial, attempt: this.layer ? this.layer.attempt + 1 : 0}
    this.cover(false)
    this.dialog.removeEventListener("cancel", this.onCancel)
    this.dialog.removeEventListener("close", this.onClose)
    this.dialog.removeEventListener("keydown", this.onKeydown)
    for (const type of PRESSES) this.dialog.removeEventListener(type, this.onPress, true)
    globalThis.document.removeEventListener("input", this.onInput, true)
    globalThis.document.removeEventListener("submit", this.onSubmit, true)
    globalThis.document.removeEventListener("fullscreenchange", this.onEscalated)
    globalThis.document.removeEventListener("pointerlockchange", this.onEscalated)
    globalThis.removeEventListener("cyfr:bring-back", this.onBringBack)
  },

  // A question's time left moves each second, in the browser, from the
  // deadline the server sent once: one ticker while a card with a countdown
  // is drawn, none otherwise. It never holds a process open.
  countdown() {
    const drawn = typeof this.dialog?.querySelector === "function" && this.dialog.querySelector("time[data-countdown]")
    if (!drawn) return this.stopCountdown()
    countdowns(this.dialog)
    if (this.ticker) return
    this.ticker = setInterval(() => countdowns(this.dialog), 1000)
    if (typeof this.ticker?.unref === "function") this.ticker.unref()
  },

  stopCountdown() {
    if (this.ticker) clearInterval(this.ticker)
    this.ticker = null
  },

  // The hook's clock for the hold: monotonic, so a change of the wall
  // clock never lengthens a hold.
  clock() {
    return globalThis.performance.now()
  },

  // The hold's end, timed from its start (`heldAt`); one timer at a time.
  timeHold() {
    this.stopHold()
    const left = HOLD_MS - (this.clock() - this.layer.heldAt)
    this.holdTimer = setTimeout(() => this.dispatch({type: "lapse"}), Math.max(0, left))
    if (typeof this.holdTimer?.unref === "function") this.holdTimer.unref()
  },

  stopHold() {
    if (this.holdTimer) clearTimeout(this.holdTimer)
    this.holdTimer = null
  },

  // A shown prompt's dialog that a patch moved is open but no longer modal;
  // closed, it is shown again (`closed`, state.js). Watched from its show
  // until the server closes it.
  watchMoves() {
    const Observer = globalThis.MutationObserver
    const body = globalThis.document && globalThis.document.body
    if (this.moves || !Observer || !body) return
    this.moves = new Observer(() => {
      const dialog = this.dialog
      if (this.gone || this.layer.phase !== "shown" || !dialog || !dialog.open) return
      if (!dialog.matches(":modal")) dialog.close()
    })
    this.moves.observe(body, {childList: true, subtree: true})
  },

  stopWatchingMoves() {
    if (this.moves) this.moves.disconnect()
    this.moves = null
  },

  // An element of the account pages' hop and return: the browser sent there
  // when its page asks, and the fragment the address carries handed over.
  mountAccount(mode) {
    if (typeof this.handleEvent === "function") {
      this.handleEvent("account:hop", ({url}) => hop(globalThis.location, url))
      // A confirmation answered in the tab the system layer opened: the
      // tab is done. A browser that keeps it open shows that it is.
      this.handleEvent("account:close", () => globalThis.close())
    }
    if (mode === "return") return this.pushAnswer()
    this.pushToken()
    if (typeof globalThis.addEventListener === "function") {
      this.onHash = () => this.pushToken()
      globalThis.addEventListener("hashchange", this.onHash)
    }
  },

  // The answer the account pages returned, taken from the address once and
  // handed to the page.
  pushAnswer() {
    const answer = takeFragment(globalThis.location, globalThis.history, globalThis.document)
    if (answer) this.pushEvent("account_answer", {answer})
  },

  // The setup token or the invitation code the address carries.
  pushToken() {
    const hash = globalThis.location ? globalThis.location.hash : ""
    this.pushEvent("account_token", {token: hash.startsWith("#") ? hash.slice(1) : hash})
  },

  // What the system layer asks of the browser; the layer decides nothing
  // from it, the CYFR does. Every hook on a page hears every push, and a
  // page may hold two layers (the page's and the panel's), so each event
  // names the layer it is for (`layer`, the layer's id) and only that
  // layer's hook acts on it: a form is submitted again once.
  handleLayerEvents() {
    if (typeof this.handleEvent !== "function") return
    this.marks = new Map()

    const on = (event, act) => this.handleEvent(event, (payload) => {
      if (payload && payload.layer === this.el.id) act(payload)
    })

    // A confirmation's key ceremony, at the account pages in a new tab; a
    // tab the browser refused brings the card back, its button the proof.
    on("system_layer:hop", ({url, ref}) => {
      if (!openTab(globalThis, url)) this.notOpened(ref)
    })

    // A confirmation given on this device: its own window, which reads the
    // change from the CYFR's record; one the device refused brings the
    // card back.
    on("system_layer:confirm_here", ({url, ref}) => {
      if (!openDevice(globalThis, url)) this.notOpened(ref)
    })

    // A change confirmed: the form that typed it, which still holds what
    // was typed, is submitted again.
    on("system_layer:resubmit", ({form}) => resubmit(globalThis.document, form))

    // A page's form marked with the prompt it asks under, and emptied of its
    // secrets when that prompt ends.
    on("system_layer:mark", ({form, prompt}) => markForm(this.marks, form, prompt))
    on("system_layer:clear", ({prompt, form}) => clearMarked(globalThis.document, this.marks, prompt, form))
  },

  // The tab or window a confirmation's proof opens was refused: the
  // layer draws the record's card again, its one button the proof.
  notOpened(ref) {
    if (typeof this.pushEventTo === "function") this.pushEventTo(this.el, "not_opened", {ref})
  },

  // A reconnect is a new page process: every request this page was waiting
  // on ended with the old one, so every form it typed for is emptied of its
  // secrets, and the new layer is handed what this tab put away.
  reconnected() {
    // A setup or invitation page's new process holds no token: hand it
    // over again. A return's answer was taken once and is not.
    if (this.el && this.el.dataset.account) {
      if (this.el.dataset.account !== "return") this.pushToken()
      return
    }
    clearAllMarked(globalThis.document, this.marks)
    this.handAway()
  },

  // What this tab put away, handed to a layer that has just started
  // (`hold_away`): the layer draws nothing until it has answered, so a
  // card put away is never shown first.
  handAway() {
    const refs = readAway(globalThis, this.el.id)
    if (refs.length === 0) {
      this.handing = false
      return this.sync()
    }
    this.handing = true
    const handover = (this.handover = {})
    // Only the layer's own answer to this hand-over ends it: a reply after
    // the connection was lost (the next connection hands the set again) or
    // one the layer refused leaves the tab's set and the dialog as they are.
    Promise.resolve(this.pushEventTo(this.el, "hold_away", {refs})).then((reply) => {
      if (this.gone || this.handover !== handover || refused(reply)) return
      this.handing = false
      this.sync()
    }, () => {})
  },

  sync() {
    if (this.handing) return
    writeAway(globalThis, this.el.id, awayRefs(this.el))
    const twice = this.drawnTwice()
    const open = this.el.dataset.open === "true" && !twice
    if (open && this.layer.phase === "hidden" && this.awaitsTyping()) return
    this.dispatch({
      type: "sync",
      open,
      promptId: this.el.dataset.promptId || null,
      acts: this.el.dataset.acts || null
    })
    if (twice) this.pushEventTo(this.el, "put_away", {id: this.el.dataset.promptId})
    for (const layer of layers) if (layer !== this && layer.drawnTwice()) layer.sync()
  },

  // Whether the person is typing in the field that has the keyboard, and
  // then the prompt is looked at again once they may have paused.
  awaitsTyping() {
    clearTimeout(this.typingTimer)
    if (!this.typed || this.typed.field !== globalThis.document.activeElement) return false
    const left = TYPING_MS - (this.clock() - this.typed.at)
    if (left <= 0) return false
    this.typingTimer = setTimeout(() => this.sync(), left)
    if (typeof this.typingTimer?.unref === "function") this.typingTimer.unref()
    return true
  },

  // Whether this listening layer draws a record another layer of the page
  // asked about and draws or keeps put away.
  drawnTwice() {
    const {listens, record, open} = this.el.dataset
    if (this.handing || listens !== "true" || open !== "true" || !record) return false
    return [...layers].some(({el}) =>
      el !== this.el && el.dataset.listens !== "true" &&
        (el.dataset.record === record || awayRefs(el).includes(record)))
  },

  // A modal prompt hides the page's frames before it shows, and gives them
  // back only once its dialog has closed. On a page that is not fullscreen
  // they are hidden before anything else it does; on one that is, once the
  // exit has settled and the frames saw it (`exit-fullscreen`). Focus goes
  // back only after the frames do: a browser may refuse to focus a frame
  // that is still hidden and inert, and Firefox does.
  dispatch(event) {
    const {state, effects} = transition(this.layer, {...event, at: this.clock()})
    this.layer = state
    const on = covers(state)
    if (on && !globalThis.document.fullscreenElement) this.cover(true)

    for (const effect of effects) {
      if (effect === "restore-focus" && !on) this.cover(false)
      this.perform(effect)
    }

    if (!on) this.cover(false)
    return effects
  },

  cover(on) {
    cover(this, on, globalThis.document)
  },

  perform(effect) {
    const doc = globalThis.document

    switch (effect) {
      case "remember-focus":
        this.returnFocus = doc.activeElement || null
        break

      case "exit-pointer-lock":
        if (doc.pointerLockElement && doc.exitPointerLock) doc.exitPointerLock()
        break

      case "exit-fullscreen": {
        const attempt = this.layer.attempt
        const wasFullscreen = Boolean(doc.fullscreenElement)
        const see = this.framesSee || framesSee
        // Settled after the layer went, it does nothing: a destroyed hook
        // never covers the page again.
        leaveFullscreen(doc)
          .then(() => (wasFullscreen && covers(this.layer) ? see() : undefined))
          .then(() => {
            if (this.gone) return
            if (covers(this.layer) && this.layer.attempt === attempt) this.cover(true)
            this.dispatch({type: "ready", attempt})
          })
        break
      }

      case "show":
        if (!this.dialog.open) {
          this.dialog.showModal()
          above(this)
        }
        this.watchMoves()
        break

      case "focus-first": {
        const first = firstFocus(this.dialog, this.stops())
        if (first) first.focus()
        break
      }

      case "close":
        this.stopWatchingMoves()
        clearForms(this.dialog)
        if (this.dialog.open) this.dialog.close()
        break

      case "restore-focus": {
        const target = this.returnFocus
        this.returnFocus = null
        if (target && target.isConnected !== false && target.focus) target.focus()
        break
      }

      case "push-put-away":
        this.pushEventTo(this.el, "put_away", {id: this.layer.promptId})
        break

      case "hold":
        holdControls(this.dialog, true)
        this.timeHold()
        break

      case "release":
        this.stopHold()
        holdControls(this.dialog, false)
        break
    }
  },

  // The prompt's controls in the order Tab reaches them.
  stops() {
    const elements = Array.from(this.dialog.querySelectorAll(FOCUSABLE))
    const order = tabOrder(elements.map(describe))
    return order.map((position) => elements[position])
  },

  // A shown prompt holds focus.
  trap(event) {
    if (this.layer.phase !== "shown") return
    const stops = this.stops()
    const current = stops.indexOf(globalThis.document.activeElement)
    const next = nextStop(stops.length, current, event.shiftKey)
    event.preventDefault()
    if (next >= 0) stops[next].focus()
  }
}

// The tab's set of what each layer put away, by the refs of the records
// its cards ask about (the root's `data-away`), kept in session storage
// under the layer's id. Storage may be absent or refuse, as in a private
// window or with site data blocked: every read and write is guarded, and
// without it a card put away comes back with its page.
export const awayKey = (layer) => `cyfr:system-layer:away:${layer}`

/** The refs `layer` put away in this tab; none when storage cannot say. */
export function readAway(win, layer) {
  try {
    const refs = JSON.parse(win.sessionStorage.getItem(awayKey(layer)) || "[]")
    return Array.isArray(refs) ? refs.filter((ref) => typeof ref === "string" && ref !== "") : []
  } catch {
    return []
  }
}

/** Keeps `refs` as what `layer` put away in this tab; an empty set leaves no key. */
export function writeAway(win, layer, refs) {
  try {
    if (refs.length > 0) win.sessionStorage.setItem(awayKey(layer), JSON.stringify(refs))
    else win.sessionStorage.removeItem(awayKey(layer))
  } catch {
    // Storage refused: the tab keeps nothing.
  }
}

// The records a layer's root keeps put away.
const awayRefs = (el) => (el.dataset.away || "").split(" ").filter(Boolean)

// A push's reply the layer refused: LiveView settles a push to a target
// with one result per target, each rejected or fulfilled.
const refused = (reply) =>
  Array.isArray(reply) && reply.some((result) => result && result.status === "rejected")

/**
 * Where a prompt's focus starts: the element it marks `data-focus-first`,
 * which a question's card marks on its heading so that neither a choice
 * nor its scrolling block holds focus as it opens; otherwise its first
 * stop.
 */
export function firstFocus(dialog, stops) {
  const marked = dialog.querySelector("[data-focus-first]")
  return marked || stops[0] || null
}

/**
 * Mark a prompt's buttons and choices as held (`on`), not yet pressable and
 * drawn in the ink of what takes no press (`app.css`), or take the mark off.
 * The mark is the hold's alone: no render of the server's gives a prompt's
 * control `aria-disabled`.
 */
function holdControls(dialog, on) {
  if (!dialog || typeof dialog.querySelectorAll !== "function") return
  for (const control of dialog.querySelectorAll(HELD)) {
    if (on) control.setAttribute("aria-disabled", "true")
    else control.removeAttribute("aria-disabled")
  }
}

/**
 * Show each `time[data-local]` under `root` in the browser's own time zone
 * and locale, in the one form a person reads a time (`shownTime/3`): the
 * server writes the instant as it answers it, in UTC, and writes it again
 * on every update, which this rewrites again. A time marked
 * `data-local="clock"` (a question's deadline) shows the hour and minute
 * alone, with the date only when it is not the browser's today; one
 * marked `data-local="day"` (when a person came, until when a link works)
 * shows the day and month alone, with the year only when it is not the
 * browser's this year; one marked `data-seconds` shows the second too.
 */
export function localTimes(root, locale = undefined, now = new Date()) {
  for (const time of root.querySelectorAll("time[data-local]")) {
    const at = new Date(time.getAttribute("datetime"))
    if (Number.isNaN(at.getTime())) continue
    const seconds = time.getAttribute("data-seconds") != null
    const form = time.getAttribute("data-local")
    time.textContent =
      form === "clock" ? clock(at, now, locale, seconds) : form === "day" ? day(at, now, locale) : shownTime(at, locale, seconds)
  }
}

function day(at, now, locale) {
  const form = {month: "short", day: "numeric"}
  return at.toLocaleDateString(locale, at.getFullYear() === now.getFullYear() ? form : {...form, year: "numeric"})
}

function clock(at, now, locale, seconds) {
  const hours = seconds ? {hour: "numeric", minute: "2-digit", second: "2-digit"} : {hour: "numeric", minute: "2-digit"}
  return at.toDateString() === now.toDateString()
    ? at.toLocaleTimeString(locale, hours)
    : at.toLocaleString(locale, {month: "short", day: "numeric", ...hours})
}

/**
 * How long a deadline still is from `now`, as a person reads a countdown:
 * minutes and seconds ("9:41 left"), hours first only when there are any
 * ("1:02:03 left"), and "0:00 left" from the deadline on.
 */
export function countdown(deadline, now) {
  const left = Math.max(0, Math.floor((deadline - now) / 1000))
  const hours = Math.floor(left / 3600)
  const minutes = Math.floor((left % 3600) / 60)
  const seconds = String(left % 60).padStart(2, "0")
  return hours > 0
    ? `${hours}:${String(minutes).padStart(2, "0")}:${seconds} left`
    : `${minutes}:${seconds} left`
}

/**
 * Write each `time[data-countdown]` under `root` as the time left until its
 * `datetime` (`countdown/2`), touching only a text that changed.
 */
export function countdowns(root, now = Date.now()) {
  if (!root || typeof root.querySelectorAll !== "function") return
  for (const time of root.querySelectorAll("time[data-countdown]")) {
    const at = Date.parse(time.getAttribute("datetime"))
    if (Number.isNaN(at)) continue
    const text = countdown(at, now)
    if (time.textContent !== text) time.textContent = text
  }
}

/**
 * A page's own `time[data-local]` shown in the browser's time zone, as the
 * layer shows its prompts' (`localTimes/2`): on mount and on every update.
 */
export const LocalTimes = {
  mounted() {
    localTimes(this.el)
  },
  updated() {
    localTimes(this.el)
  }
}

// Where a key moves the focus among a menu's `count` items from the one at
// `at`: the arrows to the next and the previous, stopping at either end,
// Home and End to the first and the last, as the panel's list walks its
// buttons; null for any other key.
export function menuStep(count, at, key) {
  const to = {ArrowDown: Math.min(at + 1, count - 1), ArrowUp: Math.max(at - 1, 0), Home: 0, End: count - 1}[key]
  return to === undefined || count === 0 ? null : to
}

/**
 * A menu a button opened (`role="menu"`, its items `role="menuitem"`): it
 * takes the focus on its first item, the arrows, Home and End move it
 * (`menuStep/3`), and Escape closes it (`menu_shut`), the focus back on
 * the button whose `aria-controls` names it.
 */
export const Menu = {
  mounted() {
    this.items()[0]?.focus()

    this.el.addEventListener("keydown", (event) => {
      if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return

      if (event.key === "Escape") {
        event.preventDefault()
        this.opener()?.focus()
        this.pushEvent("menu_shut", {})
        return
      }

      const items = this.items()
      const to = menuStep(items.length, items.indexOf(event.target), event.key)
      if (to === null) return
      event.preventDefault()
      items[to].focus()
    })
  },
  items() {
    return Array.from(this.el.querySelectorAll('[role="menuitem"]'))
  },
  opener() {
    return document.querySelector(`[aria-controls="${this.el.id}"]`)
  }
}

// The browser sent to the account pages: only an https address, or an
// http one, as a directory on this machine's loopback is.
export function hop(location, url) {
  if (!location || !accountUrl(url)) return
  location.assign(url)
}

// The account pages opened in a new tab, which the page that asked keeps
// waiting beside: no reference to this page goes with it. Whether the
// browser opened it: one that refused answers no window.
export function openTab(win, url) {
  if (!win || typeof win.open !== "function" || !accountUrl(url)) return false
  const tab = win.open(url, "_blank")
  if (!tab) return false
  try {
    tab.opener = null
  } catch (_crossOrigin) {
    // Already another origin's: it holds no reference to use.
  }
  return true
}

// The device's own confirmation page, at its shell's loopback, in the
// window of its own the CYFR app opens for it.
export function openDevice(win, url) {
  if (!win || typeof win.open !== "function" || !deviceUrl(url)) return false
  const opened = win.open(url, "_blank")
  if (!opened) return false
  try {
    opened.opener = null
  } catch (_crossOrigin) {
    // Already another origin's: it holds no reference to use.
  }
  return true
}

function deviceUrl(url) {
  return typeof url === "string" && /^http:\/\/127\.0\.0\.1:7340\/confirm\?ref=[A-Za-z0-9_-]+(&one=1)?$/.test(url)
}

function accountUrl(url) {
  return typeof url === "string" && /^https?:\/\/[^/#?]+\/account\/(sign|new)#/.test(url)
}

// The address's fragment, taken once: removed from the address and the
// history entry so a reload or a shared link carries no answer.
export function takeFragment(location, history, doc) {
  const hash = location ? location.hash : ""
  const fragment = hash.startsWith("#") ? hash.slice(1) : hash
  if (!fragment) return ""
  if (history && typeof history.replaceState === "function") {
    const path = (location.pathname || "/") + (location.search || "")
    history.replaceState(history.state, (doc && doc.title) || "", path)
  }
  return fragment
}

// Submit the form `id` names again, as its own submit would.
export function resubmit(doc, id) {
  const form = doc && typeof doc.getElementById === "function" ? doc.getElementById(id) : null
  if (form && typeof form.requestSubmit === "function") form.requestSubmit()
}

// A page's form, marked with the prompt it asks under. The mark is held
// here, by form id, never on the form: LiveView's patch of an ignored
// element drops every data attribute its render lacks, so a mark on the
// form would not outlive the page's next render.
export function markForm(marks, id, prompt) {
  if (!marks || typeof id !== "string" || id === "" || typeof prompt !== "string") return
  const ids = marks.get(prompt) || new Set()
  ids.add(id)
  marks.set(prompt, ids)
}

// The forms `prompt` asked under, and the one its end names, emptied of
// their secrets and unmarked.
export function clearMarked(doc, marks, prompt, form) {
  const ids = new Set(marks && marks.get(prompt))
  if (typeof form === "string" && form !== "") ids.add(form)
  if (marks) marks.delete(prompt)
  for (const id of ids) emptySecrets(doc, id)
}

// Every marked form emptied of its secrets: their prompts ended with the
// page process.
export function clearAllMarked(doc, marks) {
  if (!marks) return
  for (const ids of marks.values()) for (const id of ids) emptySecrets(doc, id)
  marks.clear()
}

// A page form's secret fields as the page first drew them, by the name that
// marks one (`CyfrWeb.TypedSecrets.name/1`); what else the person typed stays.
function emptySecrets(doc, id) {
  const form = doc && typeof doc.getElementById === "function" ? doc.getElementById(id) : null
  if (!form || typeof form.querySelectorAll !== "function") return
  for (const field of form.querySelectorAll('[name^="typed_secret["]')) field.value = field.defaultValue
}

// Every form in a prompt, emptied as the prompt closes.
export function clearForms(dialog) {
  const forms = dialog && typeof dialog.querySelectorAll === "function" ? dialog.querySelectorAll("form") : []
  for (const form of forms) if (typeof form.reset === "function") form.reset()
}

// A control as `focus.js` reads it.
function describe(element) {
  return {
    tabIndex: element.tabIndex,
    disabled: Boolean(element.disabled),
    hidden: element.type === "hidden" || Boolean(element.hidden) || folded(element)
  }
}

// Inside a closed `details` and not its own summary: not drawn, so no stop
// (a question card's Details holds its operation's block).
function folded(element) {
  const details = typeof element.closest === "function" ? element.closest("details:not([open])") : null
  if (!details) return false
  const summary = details.querySelector(":scope > summary")
  return !(summary && (summary === element || summary.contains(element)))
}

// Leave fullscreen and answer once the exit settled, or at once when the
// document is not fullscreen. A refused exit still settles: the prompt
// then shows in the top layer above the fullscreen element, which the
// escalation guard leaves again.
function leaveFullscreen(doc) {
  if (!doc.fullscreenElement) return Promise.resolve()

  try {
    const exit = doc.exitFullscreen ? doc.exitFullscreen() : doc.webkitExitFullscreen?.()
    return Promise.resolve(exit).catch(() => undefined)
  } catch (_error) {
    return Promise.resolve()
  }
}
