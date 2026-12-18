// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import {
  ANSWER_OF,
  BEARER_HEADER,
  CANVAS_EVENTS,
  CANVAS_VERBS,
  CREDENTIAL,
  FINAL_CLOSE_CODES,
  HANDSHAKE,
  MAX_STATE_VALUE_BYTES,
  NO_ANSWER_CLASSES,
  PAUSE_CLASSES,
  REFUSAL_EVENT,
  ROUTES,
  SOCKET_PATH,
  STATE_KEY,
  VERSION,
  answerLines,
  bearer,
  decodeConnectionMessage,
  decodeCredentialClosed,
  decodePageEvent,
  decodeToFrame,
  isActs,
  isFrameId,
  isFunctionName,
  isLinkOpen,
  isReagentRef,
  isRequest,
  isSubject,
  jsonText,
  links,
  pairKey,
  publicIdentity,
  putMessage,
  request,
  shellMessage,
  socketPath,
  subscribeMessage,
  tellMessage,
  unsubscribeMessage
} from "./wire.js"

const HANDSHAKE_TIMEOUT_MS = 30000
const MAX_QUEUED_VERBS = 32
// How long a canvas's stream that lost its connection, or that the
// endpoint ended for want of an answer, waits before it opens again: a
// second, doubling with each try that brings no picture, to half a minute.
const REOPEN_FIRST_MS = 1000
const REOPEN_MOST_MS = 30000
// How long an open, a write of the preferences, a send of acts on cards
// or a request waits for the shell's answer before it settles as
// uncertain: the shell answers at once, so only a socket that went away
// leaves one unanswered.
// Once the shell says the person is asked (`requested`), it waits for
// their decision as long as a person may take.
const ANSWER_TIMEOUT_MS = 30000
const DECISION_TIMEOUT_MS = 10 * 60 * 1000

// No failure: the two messages, whole, that browsers report when a
// ResizeObserver callback resizes what it observes (Chromium, Firefox and
// WebKit today, with its period; Chromium before, without one). An error
// whose message merely contains either is the page's own.
const BENIGN_ERRORS = Object.freeze([
  "ResizeObserver loop completed with undelivered notifications.",
  "ResizeObserver loop limit exceeded"
])

// The value a page hears, through `on`, of what the shell told its canvas.
const heard = (verb, args) =>
  verb === "covered" ? args.rects : verb === "installed" ? args.tinctures : verb === "posture" ? args.posture : args.state

const UNCERTAIN = Object.freeze({outcome: "refused", reason: "uncertain"})
const CANCELLED = Object.freeze({outcome: "cancelled"})
// A put whose connection was lost before its answer: it may have been
// saved, and it is never sent again, since a create on `base` 0 sent again
// could bring back a key removed since.
const UNKNOWN = Object.freeze({outcome: "unknown"})
// The outcomes a put's answer carries on the stream connection; the third,
// `unknown`, is the SDK's own and never an answer's.
const PUT_OUTCOMES = Object.freeze(["saved", "refused"])
// A put refused in the page, before it is sent, with the reason the socket
// would answer.
const putRefused = (reason) => Object.freeze({outcome: "refused", reason})
// A value a put or a tell cannot carry.
const NOT_JSON =
  "a value is JSON as it is given, null removing a key: NaN, an infinity, undefined, a function, a symbol, a bigint, a cycle, a toJSON and a lone surrogate are none"
// The bytes of a value's text as the endpoint counts them.
const bytesOf = (text) => new TextEncoder().encode(text).length

// The streams of a frame's scope: its kept keys and its tells. Each keeps
// the delivery contract on every frame, a canvas's or not, and a tell's
// item reaches the page as a `told` event.
const STATE_STREAM = "frame.state"
const TOLD_STREAM = "frame.told"
const SCOPE_STREAMS = Object.freeze([STATE_STREAM, TOLD_STREAM])
const CARDS_STREAM = "cards.changes"

// A refusal or a failure, as a frame reads it: the sentence as the message,
// the class as `code`, and the stage when the endpoint named one.
export class CyfrError extends Error {
  constructor(message, code, stage) {
    super(message)
    this.name = "CyfrError"
    this.code = code
    if (stage) this.stage = stage
  }
}

const isPlainObject = (value) =>
  value !== null && typeof value === "object" && !Array.isArray(value)

const unreadable = () => new CyfrError("The endpoint's answer could not be read.", "invalid_answer")
const unreachable = () => new CyfrError("The endpoint could not be reached.", "unavailable")
const noFrame = () => new CyfrError("This page is not a frame the shell opened.", "no_frame")

// How a subscription the endpoint ended before it opened rejects: as its
// refusal, but as `unavailable` with no stage, keeping the endpoint's
// sentence, when it got no answer or was paused (`PAUSE_CLASSES`), so it
// may open if asked for again later.
// A read replays safely; an invoke or an action is not read this way, since
// a server error's class says what became of its run.
const refusedOpen = (error) =>
  error === null
    ? unreachable()
    : NO_ANSWER_CLASSES.includes(error.class) || PAUSE_CLASSES.includes(error.class)
      ? new CyfrError(error.message, "unavailable")
      : new CyfrError(error.message, error.class, error.stage)

const SOCKET_SCHEMES = Object.freeze({"http:": "ws:", "https:": "wss:"})

// The SDK of one page. `win` is its window (its `parent` and `location`),
// `fetchFn` its fetch, `socketFn(url)` opens its WebSocket and `base` is
// the URL the endpoint's routes resolve against (the document's).
//
// A frame's only peer for shell verbs is the shell that created it: the
// shell posts one handshake from the parent window with a MessagePort, and
// then the frame credential over that port. Every other window message is
// ignored, and a second handshake too, so no other window can hand the
// frame a port or a credential. Requests go to the endpoint under that
// credential as a bearer, and each subscription to a stream carries it in
// its `subscribe` message; it never travels over the port or in a URL.
//
// The shell renews the credential while the frame runs and sends each new
// one over the same port: a later request or subscription is made under
// the newest, and one already sent keeps the one it was sent with.
//
// A frame reads every stream it opens over one WebSocket, its stream
// connection, opened by the first subscription ready to send and reused
// until it closes; the next subscription after that opens a new one. Each
// subscription is numbered by the client, and the endpoint's answers name
// it by that number. A closed connection ends every subscription it
// carried.
//
// A page that is not a frame has no shell and no credential. A tincture's
// page at its address (`/t/…`), as in Aqua's browser, names itself in each
// request instead (`wire.publicIdentity/1`) and sends no bearer, and opens
// no stream; any other page's data calls are refused here as `no_frame`.
//
// An invoke with `onEvent` carries an event token of its own, random, and
// keeps its handler under it until it settles. A page in Aqua's browser is
// answered one object, so its run's events are pushed to its window as
// page events (`wire.PAGE_EVENT`, `onPageEvent`), each naming the token of
// the invoke it belongs to: each goes to that invoke's handler alone, so
// two invokes at once each hear only their own run, and one that settled
// hears nothing more.
//
// A canvas's page learns it is one from the first message on its port,
// `canvas`, which comes before its credential and names its open's mode,
// data path and declared streams, and the canvas's preferences,
// appearance and person (`canvas`, and the `canvas` event), and the thread
// its frame is bound to (`thread`); a later `canvas` moves its appearance
// alone, and the `canvas` event says it; any other
// frame's first message is its credential, or the subject it was opened
// on before it (`subject`).
//
// A canvas writes its preferences (`prefs`) and sends acts on cards
// (`card`), and an app's frame asks the person for an act (`request`),
// each sent with a call number of its own and answered by the shell, or
// its bridge, with its outcome and that number: the promise each answers
// settles with the answer carrying its number, whatever order answers
// arrive in, and one never answered settles as refused `uncertain` after
// a while, never tried again; a request waits longer once the shell says
// the person is asked. A
// write's answer carries the document and the revision the shell now
// holds, which `canvas` and its event follow, so a stale write is
// answered with the document to write over. Until the first of the two, shell verbs wait, since what
// reaches the shell depends on which the page is. A canvas's streams go
// over its data path's stream connection, only the pairs it declares and
// only once the shell has told it `state` `live`; what the shell tells it after
// (`posture`, `covered`, `installed`, `state`) reaches the page through
// `on`. A canvas reports its own failure once: an uncaught error or
// unhandled rejection before `ready()` as `failed` at stage `load`, and a
// canvas that failed to load sends no `ready`. One after `ready()` is no
// failure, since a page error after the canvas started never costs the
// person their canvas; nothing is reported. Any other page reports none.
export function createClient({
  win,
  fetchFn,
  socketFn = (url) => new win.WebSocket(url),
  base,
  handshakeTimeoutMs = HANDSHAKE_TIMEOUT_MS
}) {
  const framed = win.parent !== win && win.parent !== null && win.parent !== undefined
  const standalone = framed ? null : publicIdentity(win.location && win.location.pathname)
  let frame = null
  let port = null
  let credential = null
  // `canvas` or `frame` once the port's first message says which the page
  // is, null before.
  let kind = null
  // A canvas's open: `{streams}`, its declared streams as pair keys.
  let canvas = null
  let readyCalled = false
  // The stage of the one failure this page reports, `load`, once it has
  // failed.
  let failure = null
  // The resolver of the one credential prompt this frame has asked for and
  // the shell has not yet closed.
  let prompt = null
  // Whether this canvas told the shell a stream of it was denied: once.
  let toldDenied = false
  // The handlers of the invokes with `onEvent` that have not settled, by
  // their event token.
  const pushed = new Map()
  const queued = []
  const latest = new Map()
  const handlers = new Map(CANVAS_EVENTS.map((event) => [event, new Set()]))
  // The resolvers of a canvas's subscriptions waiting for it to be shown.
  const unshown = []
  // A canvas's subscriptions something was withheld from while it was
  // frozen, settled once it is shown (`thawed`).
  const withheld = new Set()
  // The stream connection while it is not closed, and the number the next
  // subscription takes.
  let connection = null
  let nextSubscription = 1
  // The call number the next put takes; its answer carries it back.
  let nextPut = 1
  // A canvas's preferences, appearance and person, from its open and the
  // shell's answers to its writes; a tincture's subject.
  let desktop = null
  let subject = null
  // The thread a canvas's frame is bound to, from its open, or null.
  let thread = null
  // The opens, writes, sends and requests waiting for their answer, by the
  // call number each was sent with and its answers carry back, with the
  // answer verbs it hears.
  let nextCall = 1
  const calls = new Map()

  let settle
  const credentialArrived = new Promise((resolve) => {
    settle = resolve
  })

  function onWindowMessage(event) {
    if (!framed || port !== null || event.source !== win.parent) return
    const data = event.data
    if (!isPlainObject(data) || data.v !== VERSION || data.type !== HANDSHAKE) return
    if (!isFrameId(data.frame) || !event.ports || event.ports.length !== 1) return

    frame = data.frame
    port = event.ports[0]
    port.onmessage = onPortMessage
  }

  function onPortMessage(event) {
    const data = event.data
    if (!isPlainObject(data)) return

    const closed = decodeCredentialClosed(data, frame)
    if (closed.ok) {
      const waiting = prompt
      prompt = null
      if (waiting) waiting({saved: closed.saved})
      return
    }

    const told = decodeToFrame(data)
    if (told.ok) {
      if (told.message.frame === frame) onTold(told.message)
      return
    }


    if (data.v !== VERSION || data.type !== CREDENTIAL || data.frame !== frame) return
    if (typeof data.credential !== "string" || data.credential === "") return
    const first = credential === null
    credential = data.credential
    if (kind === null) known("frame")
    if (first) settle()
  }

  // A canvas's open is taken once, before the credential; what the shell
  // tells a canvas after it is held as the latest of its kind and handed
  // to the page.
  function onTold({verb: told, args}) {
    if (told === "subject") {
      if (kind === "canvas") return
      subject = Object.freeze({kind: args.kind, id: args.id})
      if (kind === null) return
      latest.set("subject", subject)
      for (const entry of handlers.get("subject")) deliver("subject", entry, subject)
      return
    }
    if (told === "canvas") {
      // A later open is the person's appearance moved (their time zone,
      // which reads their one day): it moves the appearance alone, since
      // the preferences move only by the answers to its writes.
      if (kind === "canvas") {
        desktop = {...desktop, appearance: args.appearance}
        return tellDesktop()
      }
      if (kind !== null) return
      canvas = {streams: new Set(args.streams.map(pairKey))}
      desktop = {prefs: args.prefs, appearance: args.appearance, person: args.person}
      if (args.thread) thread = Object.freeze({kind: args.thread.kind, id: args.thread.id, title: args.thread.title})
      known("canvas")
      return tellDesktop()
    }
    if (told === "requested") return asked(args.call, args.request)
    if (told === "decided" || told === "opened") return answered(told, args.call, answerOf(args))
    if (kind !== "canvas") return
    if (told === "card") return answered(told, args.call, answerOf(args))
    if (told === "prefs") {
      // Only the answer to a write still waiting moves the preferences: one
      // to a call answered already or never made would roll them back.
      const settle = take(told, args.call)
      if (!settle) return
      desktop = {...desktop, prefs: {document: args.document, revision: args.revision}}
      tellDesktop()
      return settle(answerOf(args))
    }

    const value = heard(told, args)
    latest.set(told, value)
    if (told === "state" && value === "live") {
      for (const resolve of unshown.splice(0)) resolve()
      thawed()
    }
    for (const entry of handlers.get(told)) deliver(told, entry, value)
  }

  // Light or dark, as the person's screen shows CYFR (the appearance's
  // `mode`: their own choice, or their system's where they left it to it),
  // worn by a page that declared both: one whose root's `color-scheme`
  // holds `light` and `dark` has its root set to the one told, at the open
  // and at each change, so its `light-dark()` colours follow with no code
  // of its own. A `prefers-color-scheme` media query goes on answering the
  // system's setting, not this one. A page that declared one scheme,
  // or none, is left as it was made. The declaration is read once, before
  // the first setting, which replaces it, and not before the document has
  // parsed: the SDK runs ahead of the page's own stylesheet.
  let bothSchemes = null
  let schemeWaits = false
  function wearScheme() {
    const doc = win.document
    const root = doc && doc.documentElement
    const mode = desktop && desktop.appearance && desktop.appearance.mode
    if (!root || typeof win.getComputedStyle !== "function") return
    if (mode !== "light" && mode !== "dark") return
    if (doc.readyState === "loading") {
      if (!schemeWaits) doc.addEventListener("DOMContentLoaded", wearScheme, {once: true})
      schemeWaits = true
      return
    }
    if (bothSchemes === null) {
      const declared = String(win.getComputedStyle(root).colorScheme || "").split(/\s+/)
      bothSchemes = declared.includes("light") && declared.includes("dark")
    }
    if (bothSchemes) root.style.colorScheme = mode
  }

  function tellDesktop() {
    wearScheme()
    const value = desktopValue()
    latest.set("canvas", value)
    for (const entry of handlers.get("canvas")) deliver("canvas", entry, value)
  }

  function desktopValue() {
    return desktop === null ? null : Object.freeze({...desktop})
  }

  // An answer as the page reads it: the outcome, its reason when refused,
  // for a send the entry refused, and for a write the document and
  // revision the shell holds.
  function answerOf(args) {
    const answer = {outcome: args.outcome}
    if ("reason" in args) answer.reason = args.reason
    if ("at" in args) answer.at = args.at
    if ("document" in args) Object.assign(answer, {document: args.document, revision: args.revision})
    else if ("revision" in args) answer.revision = args.revision
    return Object.freeze(answer)
  }

  // The call `call` waiting for a `verb` answer settles with `answer`; an
  // answer to a call that waits no longer, or that hears no such verb,
  // settles nothing.
  function answered(verb, call, answer) {
    const settle = take(verb, call)
    if (settle) settle(answer)
  }

  function take(verb, call) {
    const waiting = calls.get(call)
    if (!waiting || !waiting.answers.includes(verb)) return null
    calls.delete(call)
    return waiting.settle
  }

  // The person is asked for the call `call`, as the request `request`: it
  // waits on for their decision. Only the first such answer counts.
  function asked(call, request) {
    const waiting = calls.get(call)
    if (!waiting || !waiting.answers.includes("requested") || waiting.asked) return
    waiting.asked = true
    waiting.requested(request)
  }

  // An open, a write, a send or a request is sent with a call number of its
  // own and waits, a bounded while, for the answer that carries it back;
  // `onRequested` hears the request's id once the person is asked, or null
  // once it settles without.
  function awaitAnswer(name, args, onRequested = () => {}) {
    const call = nextCall++
    return new Promise((resolve) => {
      let timer = null
      const settle = (answer) => {
        clearTimeout(timer)
        onRequested(null)
        resolve(answer)
      }
      const wait = (ms) => {
        clearTimeout(timer)
        timer = setTimeout(() => {
          calls.delete(call)
          settle(UNCERTAIN)
        }, ms)
      }
      wait(ANSWER_TIMEOUT_MS)
      calls.set(call, {
        answers: ANSWER_OF[name],
        asked: false,
        requested: (request) => {
          wait(DECISION_TIMEOUT_MS)
          onRequested(request)
        },
        settle
      })
      verb(name, {...args, call})
    })
  }

  // A request's handle: its decision, carrying `requested`, the request's
  // id once the person is asked, or null when it was decided without.
  function requestHandle(decision, requested) {
    decision.requested = requested
    return decision
  }

  // Settles once the shell's last word on this canvas is `live`. The
  // bridge tells a canvas its state right after its credential, so one
  // opened hidden is known to be hidden before anything is sent.
  function shown() {
    return latest.get("state") === "live" ? Promise.resolve() : new Promise((resolve) => unshown.push(resolve))
  }

  // Each handler is called on its own, so one that throws stops no other,
  // and its error is the page's own uncaught error.
  function deliver(event, entry, value) {
    queueMicrotask(() => {
      if (handlers.get(event).has(entry)) entry.handler(value)
    })
  }

  // The page is now known to be a canvas or another frame: the verbs it
  // asked for meanwhile go, in order.
  function known(which) {
    kind = which
    for (const [name, args] of queued.splice(0)) send(name, args)
  }

  function post(name, args) {
    port.postMessage(shellMessage(name, frame, args))
  }

  // What reaches the shell: a canvas sends no `request`, nor its `ready`
  // once it failed to load, and a page that is no canvas sends none of a
  // canvas's verbs, so a request, a write or a send it asked for did not
  // run.
  function send(name, args) {
    if (
      kind === "canvas"
        ? name === "request" || (name === "ready" && failure === "load")
        : CANVAS_VERBS.includes(name)
    ) {
      if (name === "request") answered("decided", args.call, CANCELLED)
      if (name === "prefs") answered("prefs", args.call, CANCELLED)
      if (name === "card") answered("card", args.call, CANCELLED)
      return
    }
    post(name, args)
  }

  // Shell verbs before the page's kind is known wait for it, a bounded
  // number of them, though never its one failure; outside a frame there is
  // no shell and they do nothing.
  function verb(name, args = {}) {
    if (!framed) return
    if (kind !== null) send(name, args)
    else if (queued.length < MAX_QUEUED_VERBS || name === "failed") queued.push([name, args])
  }

  // An uncaught error or unhandled rejection of the page (the window's
  // `error` and `unhandledrejection`) before `ready()`. Nothing of it
  // leaves but its stage.
  function onPageError(event) {
    if (failure !== null || readyCalled) return
    if (event && BENIGN_ERRORS.includes(event.message)) return
    failure = "load"
    verb("failed", {stage: failure})
  }

  // The person's Ctrl+Alt with the left or the right arrow, pressed in a
  // frame whose kind the shell has told it: the shell moves to the previous
  // or the next thread, as the keys do on its own page. Only a key press
  // the browser made is sent, never one a script dispatched.
  function onKeydown(event) {
    if (!framed || kind === null || !event || event.isTrusted !== true) return
    if (!event.ctrlKey || !event.altKey || event.metaKey || event.shiftKey) return
    const direction = {ArrowLeft: "previous", ArrowRight: "next"}[event.key]
    if (!direction) return
    event.preventDefault()
    send("key", {direction})
  }

  // Who a request is made as: the frame's bearer, or the tincture a page in
  // Aqua's browser names; a page that is neither makes none.
  function identity() {
    if (standalone) return Promise.resolve({public: standalone})
    if (credential !== null) return Promise.resolve({credential})
    if (!framed) return Promise.reject(noFrame())

    return new Promise((resolve, reject) => {
      const timer = setTimeout(
        () => reject(new CyfrError("The shell did not hand this frame its credential.", "no_frame")),
        handshakeTimeoutMs
      )
      credentialArrived.then(() => {
        clearTimeout(timer)
        resolve({credential})
      })
    })
  }

  // The answer is read as the lines it is (`answerLines`): each event of
  // the run goes to `onEvent` as its line arrives, and the answer settles
  // the call. A frame's invoke answers its run's events before its answer;
  // any other answer is the one line.
  async function call(requestKind, fields, onEvent = null) {
    const who = await identity()
    const headers = {"content-type": "application/json"}
    if (who.credential) headers[BEARER_HEADER] = bearer(who.credential)

    let response
    try {
      response = await fetchFn(new URL(ROUTES[requestKind], base).toString(), {
        method: "POST",
        headers,
        body: JSON.stringify(request(requestKind, fields, who.public || null)),
        credentials: "omit",
        cache: "no-store",
        redirect: "error"
      })
    } catch (_error) {
      throw unreachable()
    }

    const lines = answerLines(requestKind)
    let decoded = null
    const hear = (items) => {
      for (const item of items) {
        if (decoded !== null) return
        if (!item.event) decoded = item.answer
        else if (onEvent) {
          try {
            onEvent(item.event)
          } catch (_error) {
            // The page's handler failing ends nothing: the next event still comes.
          }
        }
      }
    }

    try {
      const reader = response.body.getReader()
      const decoder = new TextDecoder()
      while (decoded === null) {
        const {done, value} = await reader.read()
        if (done) {
          hear([...lines.read(decoder.decode()), ...lines.end()])
          break
        }
        hear(lines.read(decoder.decode(value, {stream: true})))
      }
      if (decoded !== null) reader.cancel().catch(() => {})
    } catch (_error) {
      throw unreadable()
    }

    if (decoded?.ok) return decoded.value
    if (decoded?.refusal) {
      const {message, class: code, stage} = decoded.refusal
      throw new CyfrError(message, code, stage)
    }
    throw unreadable()
  }

  // A subscription is `waiting` until it may be sent, `asked` once it is on
  // the connection (its `subscribe` sent as soon as the connection opens),
  // `open` once the endpoint answers `subscribed`, and `over` once it has
  // ended, been refused or been closed. A canvas's stream that has opened
  // once is the page's until it is denied, ends or is closed: a lost
  // connection, an end for want of an answer or an end because its frame
  // is suspended makes it `waiting` again and it opens again under a new
  // number (`reopen`, `suspend`), its `delivery` the state the page reads
  // (`STREAM_STATES`).
  function subscribe(name, subject, onEvent) {
    const subscription = {
      name,
      subject,
      onEvent,
      state: "waiting",
      held: null,
      number: null,
      sent: false,
      // The credential its last `subscribe` went under.
      under: null,
      delivery: "live",
      opened: false,
      tries: 0,
      timer: null,
      missed: false,
      last: null,
      // The revision of the picture the page holds, once its `snapshot`
      // named one, and the revision of each item it heard since, by item.
      picture: null,
      seen: new Map()
    }
    const opened = new Promise((resolve, reject) => Object.assign(subscription, {resolve, reject}))
    const closed = new Promise((resolve, reject) => (subscription.closed = {resolve, reject}))
    // A broken stream the page never waits on is no failure of the page.
    closed.catch(() => {})
    const close = () => unsubscribe(subscription)
    subscription.handle = {
      /** Settles when the stream ends; rejects if the connection broke. */
      closed,
      /** End the stream: nothing more of it is delivered. */
      close,
      /**
       * On a canvas, the stream's state: `live`, `unavailable` (it opens
       * again at the time its last `unavailable` event named), `suspended`
       * (the canvas is hidden; it opens again once shown), `stale`,
       * `denied` or `ended`.
       */
      get state() {
        return subscription.delivery
      }
    }
    sendable(subscription).then(
      () => attach(subscription),
      (error) => refuse(subscription, error)
    )
    opened.close = close
    return opened
  }

  // Resolves once `subscription` may be sent: the frame holds its
  // credential and, on a canvas, the pair is one its open names and the canvas shown.
  async function sendable({name, subject}) {
    if (!framed) throw noFrame()
    await identity()
    if (canvas === null) return
    if (!canvas.streams.has(pairKey({name, subject}))) {
      throw new CyfrError("This canvas may not read that stream here.", "forbidden", "admission")
    }
    // A hidden canvas reads nothing: it subscribes once shown, and the refresh it opens with covers what it missed.
    await shown()
  }

  function refuse(subscription, error) {
    if (subscription.state !== "waiting") return
    if (subscription.opened) return deny(subscription, {class: error.code, message: error.message, stage: error.stage || "admission"})
    subscription.state = "over"
    subscription.reject(error)
  }

  function attach(subscription) {
    if (subscription.state !== "waiting") return
    subscription.missed = false
    let held
    try {
      held = connect()
    } catch (_error) {
      if (subscription.opened) return reopen(subscription)
      return refuse(subscription, unreachable())
    }
    subscription.state = "asked"
    subscription.held = held
    subscription.number = nextSubscription++
    held.subscriptions.set(subscription.number, subscription)
    if (held.open) ask(held, subscription)
  }

  // The stream connection, opened at the frame's own path: a canvas's under
  // its data path, any other frame's at `SOCKET_PATH`.
  function connect() {
    if (connection !== null) return connection
    const url = new URL(canvas !== null ? socketPath(frame) : SOCKET_PATH, base)
    url.protocol = SOCKET_SCHEMES[url.protocol] || url.protocol
    // `waiting`, the puts and tells asked for before it opened, in order;
    // `puts`, the resolvers of the puts it carries, by their call.
    const held = {socket: socketFn(url.toString()), open: false, subscriptions: new Map(), waiting: [], puts: new Map()}
    held.socket.onopen = () => {
      held.open = true
      for (const subscription of held.subscriptions.values()) ask(held, subscription)
      for (const message of held.waiting.splice(0)) held.socket.send(JSON.stringify(message))
    }
    held.socket.onmessage = (event) => onConnectionMessage(held, event.data)
    held.socket.onclose = (event) => lost(held, event && event.code)
    held.socket.onerror = () => lost(held)
    connection = held
    return held
  }

  // Sent under the newest credential, read now.
  function ask(held, subscription) {
    const {number, name, subject} = subscription
    subscription.sent = true
    subscription.under = credential
    held.socket.send(JSON.stringify(subscribeMessage(number, credential, name, subject)))
  }

  // What the endpoint says of a subscription the connection still carries;
  // an answer that does not read, or names no such subscription, moves
  // nothing.
  function onConnectionMessage(held, data) {
    let message
    try {
      message = JSON.parse(data)
    } catch (_error) {
      return
    }
    const decoded = decodeConnectionMessage(message)
    if (decoded.ok && PUT_OUTCOMES.includes(message.type)) return putAnswered(held, message)
    const subscription = decoded.ok ? held.subscriptions.get(decoded.message.sub) : undefined
    if (subscription === undefined) return

    if (message.type === "subscribed") {
      if (subscription.state !== "asked") return
      subscription.state = "open"
      subscription.delivery = "live"
      // Opened again, its picture replaces the one the page holds.
      if (subscription.opened) return told(subscription, "resync")
      subscription.opened = true
      subscription.resolve(subscription.handle)
    } else if (message.type === "event") {
      if (subscription.state === "open" && newer(subscription, message.data)) hear(subscription, heardEvent(subscription, message))
    } else if (message.type === "ended") {
      held.subscriptions.delete(subscription.number)
      if (message.reason === "frame_suspended" && canvas !== null && subscription.opened) return suspend(subscription)
      end(subscription, "error" in message ? message.error : null, null)
    } else if (subscription.state === "open" && delivered(subscription)) {
      // `snapshot`, `resync` and `stale`, a stream's that keeps the delivery contract.
      if (message.type === "snapshot") Object.assign(subscription, {delivery: "live", tries: 0})
      if (message.type === "snapshot" && "revision" in message) subscription.picture = message.revision
      if (message.type === "stale") subscription.delivery = "stale"
      // A picture's revision reaches the page: how fresh the picture is.
      const revision = message.type === "snapshot" && "revision" in message ? message.revision : null
      told(subscription, message.type, null, "at" in message ? message.at : null, revision)
    }
  }

  // Whether `subscription` keeps the delivery contract: every stream of a
  // canvas, and a scope's streams on any frame.
  function delivered(subscription) {
    return canvas !== null || SCOPE_STREAMS.includes(subscription.name)
  }

  // The item a stream's event changes, of which the page keeps the newer of
  // two: a key of `frame.state`, a card of `cards.changes`; null for any
  // other event.
  function itemOf(name, data) {
    if (!isPlainObject(data) || !Number.isInteger(data.revision)) return null
    if (name === STATE_STREAM && typeof data.key === "string") return data.key
    if (name === CARDS_STREAM && data.kind === "card" && typeof data.id === "string") return data.id
    return null
  }

  // Whether an event reaches the page: an item at or below the revision of
  // the picture the page holds is dropped, of a key the picture holds or
  // lacks, and so is one at or below the item's last; any other event
  // reaches it.
  function newer(subscription, data) {
    const item = itemOf(subscription.name, data)
    if (item === null) return true
    if (subscription.picture !== null && data.revision <= subscription.picture) return false
    const last = subscription.seen.get(item)
    if (last !== undefined && data.revision <= last) return false
    subscription.seen.set(item, data.revision)
    return true
  }

  // An event as the page hears it; on a stream that keeps the delivery
  // contract, with its change's revision and time (`Compendium.Canvas.catalog/1`).
  // A tell is heard as `told`, `{value, from, at}`.
  function heardEvent(subscription, {id, stream, data}) {
    if (!delivered(subscription)) return {id, event: stream, data}
    const at = isPlainObject(data) && typeof data.at === "string" ? data.at : null
    if (subscription.name === TOLD_STREAM && isPlainObject(data)) {
      return {id, event: "told", data: Object.freeze({value: data.value, from: data.from, at}), revision: null, at}
    }
    const revision = isPlainObject(data) && Number.isInteger(data.revision) ? data.revision : null
    return {id, event: stream, data, revision, at}
  }

  // A delivery event the page hears, `name` one of `DELIVERY_EVENTS`, a
  // `snapshot` with its picture's revision when it carries one. A fresh
  // picture replaces the one the page holds, its revision and items.
  function told(subscription, name, data = null, at = null, revision = null) {
    if (name === "resync") Object.assign(subscription, {picture: null, seen: new Map()})
    hear(subscription, {id: null, event: name, data, revision, at})
  }

  // A put's answer settles the put waiting under its call on this
  // connection, and nothing an answer names chooses what runs: its call is
  // found only among the numbers this connection issued, and what runs is
  // the resolver stored under it. An answer for no such put, or with an
  // outcome a put's answer does not carry, settles nothing.
  function putAnswered(held, message) {
    if (!PUT_OUTCOMES.includes(message.type) || !held.puts.has(message.call)) return
    const settle = held.puts.get(message.call)
    if (typeof settle !== "function") return
    held.puts.delete(message.call)
    const answer = {outcome: message.type}
    if (message.type === "saved") answer.revision = message.revision
    else {
      answer.reason = message.reason
      if ("revision" in message) answer.revision = message.revision
      if ("value" in message) answer.value = message.value
    }
    settle(Object.freeze(answer))
  }

  // Sends `message` on the stream connection, opening it if none is, once
  // it is open; a put waits there for its answer by its call. A connection
  // that cannot open, or closes before the answer, answers `unknown`.
  async function onConnection(message) {
    await identity()
    let held
    try {
      held = connect()
    } catch (_error) {
      return UNKNOWN
    }
    const answer = message.type === "put" ? new Promise((resolve) => held.puts.set(message.call, resolve)) : null
    if (held.open) held.socket.send(JSON.stringify(message))
    else held.waiting.push(message)
    return answer
  }

  // Every subscription a closed connection carried ends with it. A canvas's
  // stream opens again, unless the endpoint closed it with a code of
  // `FINAL_CLOSE_CODES`.
  function lost(held, code) {
    if (connection === held) connection = null
    for (const settle of held.puts.values()) settle(UNKNOWN)
    held.puts.clear()
    held.waiting.length = 0
    const carried = [...held.subscriptions.values()]
    held.subscriptions.clear()
    const final = FINAL_CLOSE_CODES.includes(code)
    for (const subscription of carried) {
      if (final && subscription.opened) {
        // Open, or opening again: it ends as a broken stream does.
        Object.assign(subscription, {state: "over", delivery: "ended"})
        subscription.closed.reject(unreachable())
      } else {
        end(subscription, null, unreachable())
      }
    }
  }

  // A subscription ends by the endpoint's `ended`, `error` its refusal or
  // null, or as its connection broke, `broke` the rejection. One not yet
  // open is refused; an open one's handler hears the endpoint's refusal as
  // its last event, and then its `closed` settles. A stream that keeps the
  // delivery contract and opened once opens again when no answer ended it (a broken connection,
  // a refusal of a class `NO_ANSWER_CLASSES` names) or a pause did (a class
  // `PAUSE_CLASSES` names), and ends when the endpoint ended it with none.
  // Any other refusal, of such a stream or of one not yet open, made under a
  // credential the shell has since replaced, is asked again under the
  // newest before the page hears anything; made under the newest, it
  // stands: the stream is denied, or its open refused.
  function end(subscription, error, broke) {
    const was = subscription.state
    subscription.state = "over"
    const kept = delivered(subscription) && subscription.opened
    if (kept) {
      if (broke !== null) return reopen(subscription)
      if (error !== null && (NO_ANSWER_CLASSES.includes(error.class) || PAUSE_CLASSES.includes(error.class))) return reopen(subscription)
      if (error === null && was === "asked") return reopen(subscription)
    }
    if (error !== null && subscription.under !== credential && (kept || !subscription.opened)) return askAgain(subscription)
    if (kept) {
      if (error !== null) return deny(subscription, error)
      subscription.delivery = "ended"
      return subscription.closed.resolve()
    }
    if (was === "asked") return subscription.reject(broke || refusedOpen(error))
    subscription.delivery = "ended"
    if (error !== null) hear(subscription, {id: null, event: REFUSAL_EVENT, data: error})
    if (broke) subscription.closed.reject(broke)
    else subscription.closed.resolve()
  }

  // The frame's newest credential no longer covers the stream: the page
  // hears `denied`, the refusal as its data, and the stream ends; it opens
  // again only when the page asks for it again.
  function deny(subscription, error) {
    subscription.state = "over"
    subscription.delivery = "denied"
    told(subscription, "denied", error)
    subscription.closed.resolve()
  }

  // Refused under a credential the shell has since replaced: it is asked
  // again, under the newest, once it may be sent, with nothing told the
  // page. Each credential the shell hands the frame asks once at most.
  function askAgain(subscription) {
    Object.assign(subscription, {state: "waiting", held: null, number: null, sent: false})
    sendable(subscription).then(
      () => attach(subscription),
      (error) => refuse(subscription, error)
    )
  }

  // A stream that keeps the delivery contract with no answer, or paused: the page hears `unavailable` with
  // when it opens again, and it opens then under a new number, its fresh
  // picture announced by `resync`.
  function reopen(subscription) {
    const wait = later(subscription, "unavailable")
    told(subscription, "unavailable", {retry_at: new Date(Date.now() + wait).toISOString()})
  }

  // A canvas's stream the endpoint ended because its frame is hidden and
  // its credential suspended: nothing it may reach moved, so it is not denied. It
  // waits, `suspended`, telling the page nothing, and opens again under a
  // new number once the canvas is shown, its fresh picture announced by
  // `resync`; opened again under a credential that no longer covers it, it is
  // denied then. The shell suspends the credential before it tells the
  // canvas `frozen`, so the end may come first: it waits its reopen wait
  // before reading whether the canvas is shown.
  function suspend(subscription) {
    later(subscription, "suspended")
  }

  // `subscription` waits, its `delivery` `delivery`, a while that doubles
  // with each try that brings no picture, and then opens again once it may
  // be sent; answers the wait.
  function later(subscription, delivery) {
    const wait = Math.min(REOPEN_FIRST_MS * 2 ** subscription.tries, REOPEN_MOST_MS)
    subscription.tries += 1
    Object.assign(subscription, {state: "waiting", held: null, number: null, sent: false, delivery})
    subscription.timer = setTimeout(() => {
      subscription.timer = null
      if (subscription.state !== "waiting") return
      sendable(subscription).then(
        () => attach(subscription),
        (error) => refuse(subscription, error)
      )
    }, wait)
    return wait
  }

  // From `frozen` until `live` a canvas's page hears nothing of its
  // streams, whatever order the endpoint's end for the suspended credential
  // comes in, since the two travel apart. What it would have heard is
  // dropped, not held: a stream that misses anything is opened again once
  // shown, and its fresh picture, a resync, replaces what was dropped,
  // where holding would keep an unbounded backlog the resync supersedes.
  // A stream's last word, its denial or refusal, is held and told once
  // shown. A canvas's first denial the page hears is told the shell too
  // (`denied`), which may open the canvas again; the page asks nothing by
  // it.
  function hear(subscription, event) {
    if (canvas !== null && latest.get("state") === "frozen") {
      if (subscription.state === "over") subscription.last = event
      else subscription.missed = true
      withheld.add(subscription)
      return
    }
    if (event.event === "denied" && canvas !== null && !toldDenied) {
      toldDenied = true
      verb("denied")
    }
    try {
      subscription.onEvent(event)
    } catch (_error) {
      // The page's handler failing ends nothing: the next event still comes.
    }
  }

  // Shown again: a stream's withheld last word is told, and a stream still
  // open that missed anything is opened again under a new number, on the
  // same connection, its fresh picture announced by `resync`. One that is
  // waiting opens again by itself.
  function thawed() {
    for (const subscription of [...withheld]) {
      withheld.delete(subscription)
      if (subscription.state === "over" && subscription.last) {
        const last = subscription.last
        subscription.last = null
        hear(subscription, last)
      } else if (subscription.state === "open" && subscription.missed) {
        const {held, number} = subscription
        held.subscriptions.delete(number)
        held.socket.send(JSON.stringify(unsubscribeMessage(number)))
        Object.assign(subscription, {state: "waiting", held: null, number: null, sent: false})
        attach(subscription)
      }
    }
  }

  // Ends `subscription` from the page's side, at once: the endpoint is told
  // only of one it was asked for.
  function unsubscribe(subscription) {
    const was = subscription.state
    subscription.last = null
    if (was === "over") return
    subscription.state = "over"
    subscription.delivery = "ended"
    if (subscription.timer !== null) clearTimeout(subscription.timer)
    if (subscription.held !== null) {
      subscription.held.subscriptions.delete(subscription.number)
      if (subscription.sent) subscription.held.socket.send(JSON.stringify(unsubscribeMessage(subscription.number)))
    }
    if (was === "open" || subscription.opened) subscription.closed.resolve()
    else subscription.reject(new CyfrError("The stream was closed before it opened.", "cancelled"))
  }

  const invalid = (sentence) => Promise.reject(new CyfrError(sentence, "invalid_argument"))

  const api = {
    /** The frame id the shell handed this frame, or null before the handshake. */
    get frame() {
      return frame
    },

    /** The tincture a page in Aqua's browser names itself as, from its `/t/…` address, or null. */
    get public() {
      return standalone
    },

    /**
     * On a canvas, what the shell told it of itself: `prefs` (the person's
     * preferences document for this canvas and its `revision`),
     * `appearance` (`mode`, `accent`, `locale`, `time_zone`, `safe_areas`)
     * and `person` (`name`, their display name, or null). Null until the
     * canvas's open arrives; `cyfr.on("canvas", …)` hears it then,
     * after each write, and as the person's time zone moves.
     */
    get canvas() {
      return desktopValue()
    },

    /**
     * On a canvas, the thread it draws: `{kind, id, title}`, `kind` being
     * `daily`, `workspace` or `shared` and `id` the thread's, or `daily`.
     * Null until the canvas's open arrives, and on a frame bound to no
     * thread.
     */
    get thread() {
      return thread
    },

    /**
     * On a tincture opened on a subject, that subject, `{kind, id}`, or null;
     * a tincture opened again on another hears it through `cyfr.on("subject")`.
     */
    get subject() {
      return subject
    },

    /**
     * Call a function of a reagent the tincture declares.
     * @param {string} ref - the reagent's reference, e.g. "r:local.weather:1.0.0"
     * @param {string} fn - the function's canonical name, e.g. "api#forecast",
     *   or "model:chat/chat@1.0.0#chat" for a qualified interface's
     * @param {object} [args] - its arguments by name, in their JSON form
     * @param {object} [options]
     * @param {function} [options.onEvent] - called with each event of the run
     *   the call starts, in order, as it happens, before the promise settles:
     *   `{type, execution_id, sequence, durable, delta, timestamp, data, origin}`,
     *   and `node`, the reagent, on an event it emitted; `sequence` is
     *   `<durable>` for a durable event and `<durable>.<n>` for a delta
     * @returns {Promise<any>} the reagent's result, whatever its type says,
     *   an `err` case included; CYFR's own refusal rejects with a CyfrError
     */
    invoke(ref, fn, args = {}, options = {}) {
      if (!isReagentRef(ref)) return invalid("ref must be a reagent's reference")
      if (!isFunctionName(fn)) return invalid("function must be a function's canonical name")
      if (!isPlainObject(args)) return invalid("args must be an object")
      if (!isPlainObject(options)) return invalid("options must be an object")
      const {onEvent = null} = options
      if (onEvent !== null && typeof onEvent !== "function") return invalid("onEvent must be a function")
      if (onEvent === null) return call("invoke", {ref, function: fn, args})
      const ev = eventToken()
      pushed.set(ev, onEvent)
      return call("invoke", {ref, function: fn, args, ev}, onEvent).finally(() => pushed.delete(ev))
    },

    /**
     * Run a system action the tincture declares.
     * @param {string} name - the action, "tool.action"
     * @param {object} [args] - its arguments
     */
    action(name, args = {}) {
      if (typeof name !== "string" || name === "") return invalid("an action is tool.action")
      if (!isPlainObject(args)) return invalid("args must be an object")
      return call("action", {operation: name, args})
    },

    /**
     * Open a stream the tincture declares and deliver its events, over the
     * frame's one stream connection. On a canvas, a pair the canvas does
     * not declare is refused as `forbidden` before anything is sent; asked
     * for while the canvas is hidden, it sends nothing and opens once the
     * canvas is shown. A page that is not a frame, one in Aqua's browser
     * among them, opens no stream: it is refused as `no_frame`.
     * @param {string} name - the stream's name
     * @param {string|null} subject - a literal subject, or null for a stream that takes none
     * @param {function} onEvent - called with {id, event, data} per event; a stream the
     *   endpoint ends with a refusal delivers it last, as {id: null, event: "refusal", data}.
     *   On a canvas, a stream keeps the delivery contract (`Compendium.Canvas.catalog`):
     *   each event also carries the change's `revision` and `at`, and the handler hears
     *   `snapshot` (`at`, its picture is whole), `resync` (a fresh picture follows and
     *   replaces it), `stale` (`at`, the picture's time), `unavailable` (`data.retry_at`,
     *   when the SDK opens it again, after a lost connection, an end for want of an
     *   answer or a pause, a refusal of class `rate_limited`) and `denied` (`data`, the
     *   refusal under the frame's newest credential; the stream ended), each as
     *   {id: null, event, data, revision: null, at}. A stream open when the canvas is
     *   hidden hears nothing while it is hidden, its handle's state `suspended`, and
     *   opens again once the canvas is shown, its fresh picture announced by `resync`.
     *   `frame.state` and `frame.told`, the frame's scope's kept keys and tells, keep the
     *   same contract on every frame. `frame.state`'s items are `{kind: "set" | "removed",
     *   key, value, revision, by, by_kind, at}`, its `snapshot` heard with the picture's
     *   revision as `revision`, an empty picture's too: how fresh the picture is, and the
     *   revision at or below which later items are dropped. It is no key's revision: a put's
     *   `base` is its key's own item's `revision`, or 0 for a key the picture lacks; a tell
     *   is heard as `{id: null, event: "told", data: {value, from, at},
     *   revision: null, at}`. Of `frame.state`'s keys and `cards.changes`' cards the
     *   handler hears only the newer of two items, and nothing at or below the revision
     *   of the picture it holds
     * @returns {Promise<{close: function, closed: Promise, state: string}>} once the stream is open,
     *   carrying `close()` itself, the handle's: closed before it opened, the
     *   promise rejects `cancelled`. A refusal rejects with a CyfrError of
     *   its class. An open that got no answer (the connection could not
     *   open, or broke or closed before an answer, or the endpoint could not
     *   answer) or was paused (`rate_limited`) rejects `unavailable`, and may
     *   succeed if opened again later;
     *   opened again after any other refusal, it meets the same refusal
     *   until something changes.
     */
    stream(name, subject, onEvent) {
      if (typeof name !== "string" || name === "") return invalid("stream must be a stream name")
      if (subject !== null && typeof subject !== "string") {
        return invalid("subject must be a literal subject or null")
      }
      if (typeof onEvent !== "function") return invalid("onEvent must be a function")
      return subscribe(name, subject, onEvent)
    },

    /**
     * Keep a value under a key of the frame's scope, which every screen of
     * that scope reads through `frame.state`; a null value removes the key.
     * Sent over the frame's stream connection, which must carry its open
     * `frame.state` stream. `base` is the key's revision the edit began on,
     * as the page read it, 0 for a key never there: the SDK never fills it
     * in. `send: true` makes the put a canvas change Aqua is told about: the
     * person's own Aqua in their own thread, and in a shared thread each
     * member's whose "Tell my Aqua about state changes" is on, whoever
     * made the change.
     * Answers `{outcome: "saved", revision}`; `{outcome: "refused", reason}`,
     * a `stale` one with the key's `revision` and, when the key stands, its
     * `value`, to edit again from; or `{outcome: "unknown"}` when the
     * connection was lost before the answer: it may have been saved, and it
     * is never sent again. A key outside 1 to 128 bytes of
     * `[A-Za-z0-9_.:/-]` is refused `invalid_argument`, and a value over
     * 3,072 bytes of compact JSON `too_big`, without being sent. A value
     * that is not JSON as given (NaN, an infinity, undefined, a function, a
     * symbol, a bigint, a cycle, a `toJSON` or a lone surrogate, anywhere in
     * it) rejects `invalid_argument` and nothing is sent. The value is
     * written once, at the call: what is sent is the value as it stood then.
     * @param {string} key
     * @param {any} value - any JSON, null removing the key
     * @param {{base: number, send?: boolean}} options
     * @returns {Promise<{outcome: string, revision?: number, reason?: string, value?: any}>}
     */
    put(key, value, options) {
      if (typeof key !== "string") return invalid("a key is a string")
      const text = jsonText(value)
      if (text === null) return invalid(NOT_JSON)
      if (!isPlainObject(options)) return invalid("a put names its base")
      const {base, send = false} = options
      if (!Number.isInteger(base) || base < 0) return invalid("base is the key's revision the edit began on, 0 for a key never there")
      if (typeof send !== "boolean") return invalid("send is a boolean")
      if (!framed) return Promise.reject(noFrame())
      // Past the wire's bounds, the socket's answer, and nothing is sent.
      if (!STATE_KEY.test(key)) return Promise.resolve(putRefused("invalid_argument"))
      if (bytesOf(text) > MAX_STATE_VALUE_BYTES) return Promise.resolve(putRefused("too_big"))
      // The text read back is the page's no longer: what is sent is that text.
      return onConnection(putMessage(nextPut++, key, JSON.parse(text), base, send))
    },

    /**
     * Tell the other screens of the frame's scope that hear `frame.told`
     * a value, any JSON: never kept, never answered, and never heard by
     * the frame that told it. Sent over the frame's stream connection,
     * which must carry its open `frame.told` stream. A value that is not
     * JSON as given, as `put` says, rejects `invalid_argument`, and one over
     * 3,072 bytes of compact JSON `too_big`; neither is sent. What is sent
     * is the value as it stood at the call.
     * @param {any} value
     * @returns {Promise<void>} once it is on its way
     */
    tell(value) {
      const text = jsonText(value)
      if (text === null) return invalid(NOT_JSON)
      if (!framed) return Promise.reject(noFrame())
      if (bytesOf(text) > MAX_STATE_VALUE_BYTES) {
        return Promise.reject(new CyfrError(`A tell's value is at most ${MAX_STATE_VALUE_BYTES} bytes of compact JSON.`, "too_big"))
      }
      return onConnection(tellMessage(JSON.parse(text))).then(() => undefined)
    },

    /**
     * Ask the shell to open a tincture: a tincture reference, e.g.
     * "t:local.weather", and optionally what to open it on, `{kind, id}`,
     * a kind that tincture declares in `tincture.subjects` (run, thread,
     * schedule, entry or file). The tincture is handed the subject at its
     * open (`cyfr.subject`); opening it does nothing more. From a canvas
     * the shell acts on it while the canvas is shown. Answers what came of
     * it: `{outcome: "opened"}`,
     * `{outcome: "refused", reason}` with the refusal's class
     * (`invalid_argument`, on a canvas, for a subject the tincture does not
     * take when `installed` lists it; `not_found` for every other refusal,
     * so a tincture that is not a canvas learns nothing of what is
     * installed), or
     * `{outcome: "cancelled"}` when the shell did not act on it.
     * @returns {Promise<{outcome: string, reason?: string}>}
     */
    open(ref, on = null) {
      if (on !== null && !isSubject(on)) return invalid("a subject is exactly a kind and an id")
      if (!framed) return Promise.resolve(CANCELLED)
      return awaitAnswer("open", on === null ? {ref} : {ref, subject: on})
    },

    /**
     * The links of a text, e.g. a card's, for the page to draw, in order:
     * each `http` or `https` address standing as a word of its own, the
     * punctuation around it left out, as `{url, start, end}`, its place in
     * the text, so `text.slice(start, end)` is `url` and no two overlap:
     * the page draws each where it stands and searches nothing. A
     * `javascript:` address, a word that only resembles an address and one
     * that names a user stay text.
     * @param {string} text
     * @returns {{url: string, start: number, end: number}[]}
     */
    links(text) {
      return links(text)
    },

    /**
     * Ask the shell to open a link drawn from a card's text: the card's id,
     * the revision whose text the page read it from, and the link as
     * `url` of what `links` found. CYFR opens it only when it finds that link in the
     * card's stored text at that revision, on a card the canvas is shown;
     * while the person's press still counts it opens at once, and otherwise
     * CYFR draws the link for the person to press. Answers what came of it
     * as `open` does: `{outcome: "opened"}`, `{outcome: "refused", reason}`
     * (`not_found` for a link the card does not hold), or `{outcome:
     * "cancelled"}`.
     * @param {string} card - the card's id
     * @param {number} revision - the card's revision the link was read at
     * @param {string} url - the link
     * @returns {Promise<{outcome: string, reason?: string}>}
     */
    openLink(card, revision, url) {
      if (!isLinkOpen({card, revision, url, call: 1})) {
        return invalid("a link to open names a card by its id, its revision and the link")
      }
      if (!framed) return Promise.resolve(CANCELLED)
      return awaitAnswer("open", {card, revision, url})
    },

    /**
     * On a canvas, write the person's preferences for it: `document`,
     * `{widgets: {<id>: {on, rect, <field>…}}, canvas: {<field>…}}`, each
     * widget it names replacing that widget's whole entry, over the
     * revision the canvas holds. Answers `{outcome, document, revision}`:
     * `saved`, `stale` (another write came first; the document is the
     * current one, to write over), `refused` with its `reason`, or
     * `cancelled` when the shell did not act on it.
     * @returns {Promise<{outcome: string, document: object, revision: number, reason?: string}>}
     */
    prefs(document) {
      if (document === null || typeof document !== "object" || Array.isArray(document)) {
        return invalid("preferences are an object")
      }
      if (!framed) return Promise.resolve(CANCELLED)
      return awaitAnswer("prefs", {document})
    },

    /**
     * On a canvas, open one of CYFR's own pages by its key, e.g.
     * "schedules" or "vault", and optionally at one record on it, by its
     * id, e.g. a thread's.
     */
    settings(page, ref = null) {
      verb("settings", ref === null ? {page} : {page, ref})
    },

    /**
     * Ask the person for an act only they may do: an operation by its
     * name, "tool.action", with its arguments. The person decides in
     * CYFR's own prompt, never in the frame, and the frame performs
     * nothing: CYFR runs what they approve. Which operations a frame may
     * ask for, and what the person is shown, are CYFR's. Only from an
     * app's frame the person can see: a canvas asks for nothing, and its
     * request settles `{outcome: "cancelled"}` at once.
     * @param {string} operation - "tool.action"
     * @param {object} [args] - its arguments
     * @returns {Promise<{outcome: string, reason?: string}> & {requested: Promise<string|null>}}
     *   the decision: `{outcome: "approved"}` once it ran, `{outcome:
     *   "refused", reason}` (`declined` when the person refused it, or a
     *   refusal's class when CYFR did), or `{outcome: "cancelled"}`, as
     *   when the frame was hidden, with `reason` `busy`, `expired` or
     *   `dismissed` when CYFR says why.
     *   One that got no answer settles refused `uncertain`.
     *   `requested` resolves with the request's id once the person is
     *   asked, or with null when it was decided without asking them.
     *   Arguments outside the wire reject `invalid_argument`.
     */
    request(operation, args = {}) {
      if (!isRequest(operation, args)) {
        const refused = invalid("a request names tool.action with an object of arguments")
        return requestHandle(refused, Promise.resolve(null))
      }
      if (!framed) return requestHandle(Promise.resolve(CANCELLED), Promise.resolve(null))
      let heard
      const requested = new Promise((resolve) => (heard = resolve))
      return requestHandle(awaitAnswer("request", {operation, args}, heard), requested)
    },

    /**
     * On a canvas, show a file of a card of the thread it draws, by the
     * file item's id: CYFR opens it in its own large view, or downloads it.
     * It answers nothing.
     */
    show(file) {
      verb("show", {file})
    },

    /**
     * On a canvas, act on cards of the thread it draws: `acts`, a list of
     * one or more entries, each one act on one card, no card named twice:
     * `{card, act: "answer", question, picked, words}`, `question` the
     * card's question as its stream publishes it, with `picked`, at most
     * eight places of its choices counted from 0, `words`, a string, or
     * both; `{card, act: "dismiss"}`; or `{card, act: "change",
     * set, base}`, `set` holding one or more of `title`, `text` and `params`,
     * each the field's new value whole, and `base` the card's revision the
     * page read when the edit began, which the SDK never fills in. The list
     * has no count. It needs no input
     * of the person's: the canvas sends when it decides, while it is shown.
     * Every act is written, or none is. Answers `{outcome: "accepted"}`,
     * every act standing on its card; `{outcome: "refused", reason, at}`,
     * the refusal's class and the index of the entry refused, nothing
     * written, with `revision`, the card's revision that stands now, when
     * the reason is `stale`: another change landed after the one `base`
     * names, so read the card again and change it then; `{outcome: "cancelled"}`, not run since the canvas was not
     * shown live; or, when no answer came within half a minute,
     * `{outcome: "refused", reason: "uncertain"}`, with no `at`: the acts
     * may have been written, and the canvas's stream says what stands.
     * Nothing is tried again. A list outside these shapes rejects
     * `invalid_argument` and sends nothing.
     * @returns {Promise<{outcome: string, reason?: string, at?: number, revision?: number}>}
     */
    card(acts) {
      if (!isActs(acts)) {
        return invalid("acts are one or more answers with a question, dismissals or changes with a set, each card named once")
      }
      if (!framed) return Promise.resolve(CANCELLED)
      return awaitAnswer("card", {acts})
    },

    /**
     * On a canvas, hear what the shell tells it: `installed` (the installed
     * tinctures, `[{ref, name, icon, open}]`), `posture` (`desk` or
     * `hand`), `covered` (the rects of it, `{x, y, width, height}` in its
     * own pixels, that the shown tinctures cover), `state` (`live` or
     * `frozen`) or `canvas` (as `cyfr.canvas` reads it); on another tincture,
     * `subject`, what it was opened on again. The latest value, if one has
     * come, is handed to a new handler first.
     * @returns {function} stops the handler hearing more
     */
    on(event, handler) {
      if (!CANVAS_EVENTS.includes(event)) {
        throw new TypeError("cyfr.on takes installed, posture, covered, state, canvas or subject")
      }
      if (typeof handler !== "function") throw new TypeError("cyfr.on takes a function")
      const entry = {handler}
      handlers.get(event).add(entry)
      if (latest.has(event)) deliver(event, entry, latest.get(event))
      return () => {
        handlers.get(event).delete(entry)
      }
    },

    /** Close this frame. */
    close() {
      verb("close")
    },

    /** Set this frame's title. */
    title(title) {
      verb("title", {title})
    },

    /** Tell the shell the tincture is ready. */
    ready() {
      readyCalled = true
      verb("ready")
    },

    /**
     * Ask the person for a secret through the shell's own prompt, stored in
     * the vault as the entry `name`. The frame never sees the value. Only
     * from a frame the person can see: one sent from a hidden or frozen
     * frame is dropped and resolves `{saved: false}` at once.
     * @param {string} name - the vault entry's name
     * @returns {Promise<{saved: boolean}>} once the prompt closes: whether an
     *   entry was saved, and nothing else. One prompt at a time: a second ask
     *   while one is open rejects as `pending`.
     */
    credential(name) {
      if (typeof name !== "string" || name === "") return invalid("a vault entry has a name")
      if (!framed) return Promise.reject(noFrame())
      if (prompt !== null) {
        return Promise.reject(new CyfrError("A credential prompt is already open.", "pending"))
      }
      return new Promise((resolve) => {
        prompt = resolve
        verb("credential", {name})
      })
    }
  }

  // A run's event pushed to the page: to the handler of the invoke whose
  // token it names, if that invoke has not settled; any other is dropped.
  function onPageEvent(event) {
    const heard = decodePageEvent(event && event.detail)
    const onEvent = heard && pushed.get(heard.ev)
    if (!onEvent) return
    try {
      onEvent(heard.event)
    } catch (_error) {
      // The page's handler failing ends nothing: the next event still comes.
    }
  }

  return {api: Object.freeze(api), onWindowMessage, onPageError, onKeydown, onPageEvent}
}

// A fresh event token: 16 random bytes as 32 lowercase hexadecimal digits.
function eventToken() {
  const bytes = globalThis.crypto.getRandomValues(new Uint8Array(16))
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("")
}
