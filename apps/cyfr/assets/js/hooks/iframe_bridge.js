// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import {
  ANSWER_VERBS,
  APP_ANSWERS,
  CREDENTIAL,
  HANDSHAKE,
  TOLD_VERBS,
  VERSION,
  credentialClosed,
  decodeCanvasHandshake,
  decodeFrameHandshake,
  decodeShellMessage,
  toFrameMessage
} from "../sdk/wire.js"
import {
  CREDENTIAL_CLOSED_EVENT,
  FRAME_BEARER_EVENT,
  FRAME_KEY_EVENT,
  FRAME_STATE_EVENT,
  SHELL_STATES,
  TO_CANVAS_EVENT,
  acting,
  nextStanding
} from "../canvas/signals.js"

// What a canvas's frame may send the shell, by its open's mode: a
// validation frame only whether it came up.
const FROM_CANVAS = Object.freeze({
  live: Object.freeze(["ready", "failed", "card", "open", "prefs", "settings", "show", "key", "denied"]),
  validation: Object.freeze(["ready", "failed"])
})

// What the shell tells a canvas after its open, the latest of each held
// and posted again after its handshake, in this order.
const TOLD = TOLD_VERBS

// An app's verbs that move the person's screen or ask the person, which
// reach the view only from its shown frame.
const APP_SHOWN = Object.freeze(["request", "key", "credential"])

// The verbs the bridge answers when it drops one, by the frame's kind: a
// canvas's open, write and send of acts; an app's open, request and
// credential.
const ANSWERED = Object.freeze({
  canvas: Object.freeze(["open", "prefs", "card"]),
  app: Object.freeze(["open", "request", "credential"])
})

/**
 * IframeBridge hook — the shell's end of a tincture frame's MessagePort.
 *
 * On the frame's first load the shell asks the view for the frame's
 * credential, posts the frame one handshake carrying a fresh MessagePort and
 * the frame id, and sends the credential over that port only. From then on
 * the port is the frame's only way to the shell: this hook listens to no
 * window message at all, so a message from any other window, the frame's
 * own window included, reaches nothing. What arrives on the port must be a
 * shell verb for this frame (`Prima.TinctureWire`); anything else — another
 * frame's id, an unknown verb, a verb carrying data — is dropped and
 * counted in `data-dropped`, and what is not dropped reaches the view as
 * `frame_verb`. The count is the hook's: a patch of the frame's element
 * takes the view's attributes, which carry none, so it is written again
 * after every patch.
 *
 * A canvas's frame (`data-frame-kind="canvas"`, a canvas or a validation
 * frame) is answered a canvas block beside its credential
 * (`decodeCanvasHandshake`); a reply the wire refuses hands the frame
 * nothing. Over the port it is posted its open as the `canvas` message,
 * then its credential as every frame is, then the latest `posture`,
 * `covered`, `installed` and `state` the shell told it, and each one
 * after as it comes: the canvas hook's (`cyfr:to-canvas`), and each change
 * of its shell state. The shell's answers to its write of its preferences
 * and its send of acts on cards (`prefs`, `card`) are posted once as they
 * come, never held for a later handshake. An app's frame is posted the
 * answers to its request (`requested`, `decided`) once its port is open,
 * and nothing else of a canvas's messages. A canvas that has its open is
 * posted it again, with the person's appearance, as that appearance moves
 * (`cyfr:to-canvas` with `appearance`). A value the wire refuses is
 * never posted. An app's frame opened on a subject is posted it
 * (`subject`) before its credential, and a new one as the app is opened
 * again on it (`cyfr:to-canvas` with `subject`).
 *
 * From a canvas only `ready`, `failed`, `card`, `open`, `prefs`,
 * `settings`, `show` and `key` reach the view, and from a validation frame
 * only `ready` and `failed`. A canvas's `ready` and `failed` are forwarded
 * whatever its shown state; its other verbs while the frame is shown and
 * acting. From an app every verb but `card` reaches the view while it
 * acts, and its `request`, `key` and `credential` only while it is also
 * shown. No verb waits on an input of the person's. A `key`
 * the bridge forwards, from any frame, goes to no view: it is the chord of
 * its arrow on this page, handed to the `Canvas` hook as `cyfr:frame-key`
 * from the frame's element, so it does what the same keys pressed on the
 * shell's page do.
 *
 * A verb the bridge drops is counted. An open, a write of the preferences,
 * a send of acts and an app's request are answered `cancelled` over the
 * port (as `opened`, `prefs`, `card` or `decided`) under its call number,
 * naming no reason, and an app's credential as its prompt closed with
 * nothing saved. An open, a write, a send or a request whose call number
 * is no higher than the last the frame used is a replay or a forgery of
 * another call's, and is dropped first, unanswered and never forwarded.
 *
 * A later load (a reload, or the frame navigating itself) gets no second
 * handshake: the port is closed and the frame is spent until the person
 * opens the tincture again. A canvas's frame that loads again is reported
 * to the view as `frame_gone`.
 *
 * A frame acts only while it is live and the view's socket is up. The
 * shell renders the frame's state in `data-frame-state` and signals each
 * change through the canvas (`cyfr:frame-state`, `assets/js/canvas/`); a
 * frozen frame, or any frame while the socket is down, is made inert and
 * every verb it posts is dropped and counted, except a frozen canvas's
 * `ready` and `failed`: those report how its page loaded and runs, not an
 * act, and reach the view whether the canvas is shown or hidden while the
 * socket is up. Its port stays open, so the frame acts again once it is
 * live and the socket is back.
 *
 * When the shell rotates a frame's credential, renewing it while the frame
 * runs or resuming it once shown again, the canvas signals
 * `cyfr:frame-bearer` on that frame's element, and the bridge sends the
 * new credential over the port it handed the frame, as the handshake's
 * `cyfr:credential` message. One that arrives before the handshake or
 * after a later load goes nowhere.
 *
 * When the credential prompt a frame's `credential` verb asked for closes,
 * the canvas signals `cyfr:credential-closed` on the frame's element with
 * whether an entry was saved, and the bridge tells the frame that over the
 * port and nothing more.
 */
const IframeBridge = {
  mounted() {
    this._frameId = this.el.dataset.frameId
    this._canvas = this.el.dataset.frameKind === "canvas"
    // A canvas's open mode, once its handshake is handed over.
    this._mode = null
    this._loads = 0
    this._port = null
    this._told = new Map()
    this.dropped = 0

    this._standing = {state: "live", connected: true}
    this._apply(this.el.dataset.frameState === "frozen" ? "frozen" : "live")

    this._onLoad = () => this._handshake()
    this.el.addEventListener("load", this._onLoad)

    this._onState = (event) => this._apply(event.detail && event.detail.state)
    this.el.addEventListener(FRAME_STATE_EVENT, this._onState)

    this._onCredentialClosed = (event) => this._credentialClosed(event.detail && event.detail.saved)
    this.el.addEventListener(CREDENTIAL_CLOSED_EVENT, this._onCredentialClosed)

    this._onToCanvas = (event) => event.detail && this._tell(event.detail.verb, event.detail.args)
    this.el.addEventListener(TO_CANVAS_EVENT, this._onToCanvas)

    this._onBearer = (event) => this._replace(event.detail && event.detail.credential)
    this.el.addEventListener(FRAME_BEARER_EVENT, this._onBearer)

    // The highest call number the frame has numbered an open, a write, a
    // send or a request with: a frame numbers its calls upward, so one not
    // above it was used already, pending or answered.
    this._lastCall = 0
    // The preferences the frame holds as the shell last told it, for a
    // write the bridge answers itself.
    this._prefs = null
    // A canvas's open as it was last posted, posted again with a moved
    // appearance (`_reappear`).
    this._open = null
  },

  _replace(credential) {
    if (!this._port || typeof credential !== "string" || credential === "") return
    this._sendCredential(credential)
  },

  _credentialClosed(saved) {
    if (this._port) this._port.postMessage(credentialClosed(this._frameId, saved === true))
  },

  _apply(signal) {
    this._standing = nextStanding(this._standing, signal)
    this.el.inert = !acting(this._standing)
    if (SHELL_STATES.includes(signal)) this._tell("state", {state: signal})
  },

  // Hold what the shell tells a canvas as the latest of its kind, and post
  // it once the canvas has its open; post an answer once, holding nothing
  // but the preferences it carries, to a canvas once it has its open and
  // to an app once its port is open. One the wire refuses is neither.
  _tell(verb, args) {
    if (!this._canvas && verb === "subject") return this._retell(args)
    if (verb === "appearance") return this._canvas ? this._reappear(args) : undefined
    const takes = this._canvas ? TOLD.includes(verb) || ANSWER_VERBS.includes(verb) : APP_ANSWERS.includes(verb)
    if (!takes) return
    let message
    try {
      message = toFrameMessage(verb, this._frameId, args)
    } catch (_error) {
      return
    }
    if (verb === "prefs") this._prefs = {document: args.document, revision: args.revision}
    if (TOLD.includes(verb)) this._told.set(verb, message)
    if (this._port && (this._mode !== null || !this._canvas)) this._port.postMessage(message)
  },

  // The person's appearance moved (their time zone): a canvas that has its
  // open is posted it again with that appearance, which its page takes as
  // its appearance alone; one not open yet is handed it by its handshake.
  // One the wire refuses is not posted.
  _reappear(appearance) {
    if (!this._open || !this._port) return
    const open = {...this._open, appearance}
    let message
    try {
      message = toFrameMessage("canvas", this._frameId, open)
    } catch (_error) {
      return
    }
    this._open = open
    this._port.postMessage(message)
  },

  // An app opened again on another subject is posted it, once its port is
  // open; one the wire refuses is not.
  _retell(subject) {
    if (!this._port) return
    try {
      this._port.postMessage(toFrameMessage("subject", this._frameId, subject))
    } catch (_error) {
      // Not a subject the wire carries.
    }
  },

  // A verb the bridge dropped that waits for an answer: an open, a write of
  // the preferences, a send of acts and an app's request are told they did
  // not run; an app's credential, as its prompt closed with nothing saved,
  // so its page may ask again.
  _cancelled(message) {
    const {verb, args} = message
    if (verb === "open") {
      this._tell("opened", {call: args.call, outcome: "cancelled"})
    } else if (verb === "request") {
      this._tell("decided", {call: args.call, outcome: "cancelled"})
    } else if (verb === "prefs" && this._prefs) {
      this._tell("prefs", {call: args.call, outcome: "cancelled", ...this._prefs})
    } else if (verb === "card") {
      this._tell("card", {call: args.call, outcome: "cancelled"})
    } else if (verb === "credential") {
      this._credentialClosed(false)
    }
  },

  _handshake() {
    this._loads += 1

    if (this._loads > 1) {
      this._closePort()
      if (this._canvas) this.pushEvent("frame_gone", {frame: this._frameId})
      return
    }

    this.pushEvent("frame_handshake", {frame: this._frameId}, (reply) => {
      const frame = this.el.contentWindow
      if (!reply || !frame || this._loads !== 1) return
      if (this._canvas) this._handOverCanvas(frame, reply)
      else this._handOver(frame, reply)
    })
  },

  // An app's frame is handed its port, the subject it was opened on, if
  // any, and its credential.
  _handOver(frame, reply) {
    const decoded = decodeFrameHandshake(reply)
    if (!decoded.ok) return
    this._openPort(frame)
    if (decoded.subject) this._port.postMessage(toFrameMessage("subject", this._frameId, decoded.subject))
    this._sendCredential(decoded.credential)
  },

  // A canvas's frame is handed its port, its open, its credential and the
  // latest the shell told it, in that order, so the page knows it is a
  // canvas before it holds a credential to send anything with.
  _handOverCanvas(frame, reply) {
    const decoded = decodeCanvasHandshake(reply, this._frameId)
    if (!decoded.ok) return

    this._openPort(frame)
    this._mode = decoded.canvas.mode
    this._open = decoded.canvas
    this._prefs = decoded.canvas.prefs
    this._port.postMessage(toFrameMessage("canvas", this._frameId, decoded.canvas))
    this._sendCredential(decoded.credential)
    for (const verb of TOLD) {
      if (this._told.has(verb)) this._port.postMessage(this._told.get(verb))
    }
  },

  _openPort(frame) {
    const channel = new MessageChannel()
    this._port = channel.port1
    this._port.onmessage = (event) => this._receive(event.data)

    // The frame is sandboxed without allow-same-origin, so its origin is
    // opaque and no targetOrigin but "*" matches it. What this message
    // carries is the port and the frame id; the credential goes over the
    // port, which only the document that received it holds.
    frame.postMessage({v: VERSION, type: HANDSHAKE, frame: this._frameId}, "*", [channel.port2])
  },

  _sendCredential(credential) {
    this._port.postMessage({v: VERSION, type: CREDENTIAL, frame: this._frameId, credential})
  },

  _receive(data) {
    const decoded = decodeShellMessage(data)

    if (!decoded.ok || decoded.message.frame !== this._frameId) {
      this._drop()
      return
    }

    const {message} = decoded
    const answered = ANSWERED[this._canvas ? "canvas" : "app"].includes(message.verb)

    // A call number used already is a replay or a forgery, and an answer
    // under it, the bridge's or the shell's, would settle the call that
    // number belongs to: it is dropped and answered nothing.
    if (answered && "call" in message.args) {
      if (message.args.call <= this._lastCall) {
        this._drop()
        return
      }
      this._lastCall = message.args.call
    }

    if (!this._forwards(message.verb)) {
      this._drop()
      if (answered) this._cancelled(message)
      return
    }

    // The thread keys are the shell page's own chord, taken on this page.
    if (message.verb === "key") {
      this.el.dispatchEvent(
        new CustomEvent(FRAME_KEY_EVENT, {bubbles: true, detail: {direction: message.args.direction}})
      )
      return
    }

    this.pushEvent("frame_verb", {frame: this._frameId, message})
  },

  // Whether a verb this frame posted reaches the view, which it can only
  // while the socket is up: of an app's frame, every verb but a send of
  // acts while it acts, a request, key or credential only while it is
  // also shown; of a canvas's, those its mode sends, `ready`, `failed` and
  // `denied` whether it is shown or hidden (the view reads its own state of
  // the frame), and the rest only on the shown, acting frame.
  _forwards(verb) {
    if (!this._standing.connected) return false
    if (!this._canvas) {
      if (verb === "card" || !acting(this._standing)) return false
      return !APP_SHOWN.includes(verb) || this._shown()
    }
    if (!(FROM_CANVAS[this._mode] || []).includes(verb)) return false
    if (verb === "ready" || verb === "failed" || verb === "denied") return true
    return acting(this._standing) && this._shown()
  },

  // The frame is drawn for the person: its wrapper shown, and neither it
  // nor anything around it inert.
  _shown() {
    const el = this.el
    if (el.inert === true || typeof el.closest !== "function") return false
    const wrapper = el.closest("[data-canvas-shown]")
    return wrapper !== null && wrapper.dataset.canvasShown === "true" && el.closest("[inert]") === null
  },

  _drop() {
    this.dropped += 1
    this.el.dataset.dropped = String(this.dropped)
  },

  updated() {
    if (this.dropped > 0) this.el.dataset.dropped = String(this.dropped)
  },

  // A closed port ends the frame's verbs.
  _closePort() {
    if (this._port) {
      this._port.onmessage = null
      this._port.close()
      this._port = null
    }
    this._mode = null
  },

  destroyed() {
    this.el.removeEventListener("load", this._onLoad)
    this.el.removeEventListener(FRAME_STATE_EVENT, this._onState)
    this.el.removeEventListener(CREDENTIAL_CLOSED_EVENT, this._onCredentialClosed)
    this.el.removeEventListener(TO_CANVAS_EVENT, this._onToCanvas)
    this.el.removeEventListener(FRAME_BEARER_EVENT, this._onBearer)
    this._closePort()
  }
}

export default IframeBridge
