// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The wire between a tincture's frame, the endpoint and the shell, as
// `Prima.TinctureWire` defines it: the frame posts `invoke` and `action`
// requests to the endpoint under its credential, reads its streams over one
// WebSocket, its stream connection, and sends shell verbs to the shell over
// its MessagePort. `tests/fixtures/tincture_wire.json` pins both sides; the
// SDK's tests read it.
//
// Beside it, the messages the shell sends the frame over the port: its port
// and its credential, a tincture's subject, and to a canvas its open
// (`canvas`), what the shell tells it (`posture`, `covered`, `installed`,
// `state`) and its answers (`prefs`, `card`), to any frame the answer to its
// open (`opened`), and to an app's frame the answers to its request
// (`requested`, `decided`). They pass only between
// the shell's bridge and the SDK, so they are defined here, once; the
// frame's are pinned by the fixture's `canvas` section, whose `handshake`
// rows are the server's reply the bridge reads them from.

export const VERSION = 1

export const BEARER_HEADER = "authorization"

export const ROUTES = Object.freeze({
  invoke: "/_f/v1/invoke",
  action: "/_f/v1/action"
})

export const VERBS = Object.freeze([
  "open",
  "close",
  "title",
  "ready",
  "credential",
  "failed",
  "prefs",
  "settings",
  "request",
  "show",
  "card",
  "key",
  "denied"
])

// The verbs only a canvas sends: from any other frame the SDK sends none
// of them, and the shell drops them.
export const CANVAS_VERBS = Object.freeze(["failed", "prefs", "settings", "show", "card", "denied"])

// Where a `key` moves: to the previous thread or the next.
export const KEY_DIRECTIONS = Object.freeze(["previous", "next"])

// The kinds of subject a tincture is opened on (`Prima.Manifest.Tincture`).
export const SUBJECT_KINDS = Object.freeze(["run", "thread", "schedule", "entry", "file"])

// What an open comes to: opened, refused (a refusal's class) or cancelled.
export const OPEN_OUTCOMES = Object.freeze(["opened", "refused", "cancelled"])
// What a write of the preferences comes to.
export const PREFS_OUTCOMES = Object.freeze(["saved", "stale", "refused", "cancelled"])
// What a canvas's send of acts on cards comes to: every act written, refused
// with the index of the entry refused (`at`), or not run.
export const CARD_OUTCOMES = Object.freeze(["accepted", "refused", "cancelled"])
// The fields a change of a card sets, one or more of them, each whole.
export const CARD_SET_FIELDS = Object.freeze(["title", "text", "params"])
// The kinds of thread a canvas frame is bound to: a person's daily or
// workspace thread, or a shared one, whose canvas carries no preferences.
export const THREAD_KINDS = Object.freeze(["daily", "workspace", "shared"])
// What a request comes to, as `decided` says: approved and run, refused
// (`declined` by the person, or a refusal's class) or cancelled, perhaps
// naming why: `busy` (another request of the frame waited), `expired` or
// `dismissed`.
export const REQUEST_OUTCOMES = Object.freeze(["approved", "refused", "cancelled"])
export const REQUEST_CANCEL_REASONS = Object.freeze(["busy", "expired", "dismissed"])

// Where a frame that posts `failed` failed: before its `ready`, or after.
export const STAGES = Object.freeze(["load", "runtime"])

// Shell to frame, over `window.postMessage` with the port transferred: the
// frame id, and nothing else.
export const HANDSHAKE = "cyfr:handshake"

// Shell to frame, over the port only: the frame credential.
export const CREDENTIAL = "cyfr:credential"

// Shell to frame, over the port only: the credential prompt the frame's
// `credential` verb asked for closed, and whether an entry was saved
// (`saved`, a boolean). Nothing else of the prompt reaches the frame: not
// the value, not why it was not saved.
export const CREDENTIAL_CLOSED = "cyfr:credential-closed"

// The message the bridge posts for a closed prompt.
export function credentialClosed(frame, saved) {
  return {v: VERSION, type: CREDENTIAL_CLOSED, frame, saved: saved === true}
}

// A closed-prompt message read back: `{ok: true, saved}` for this frame's,
// `{ok: false}` for anything else.
export function decodeCredentialClosed(data, frame) {
  if (!isObject(data) || data.v !== VERSION || data.type !== CREDENTIAL_CLOSED) return {ok: false}
  if (!only(data, ["v", "type", "frame", "saved"]) || data.frame !== frame) return {ok: false}
  if (typeof data.saved !== "boolean") return {ok: false}
  return {ok: true, saved: data.saved}
}

const FRAME_ID = /^[A-Za-z0-9_-]{8,64}$/
// An entry's reference begins with its kind, one letter: r a reagent, t a
// tincture. The rest is the server's to read (`Prima.EntryRef`).
const ENTRY_REF = /^(r|t):\S+$/
const MAX_TITLE = 120
// A page's key, as Prism names its pages (`Prima.TinctureWire.page?/1`).
const PAGE = /^[a-z][a-z0-9_]{0,31}$/
// What a tincture is opened on (`Prima.TinctureWire.subject_id?/1`).
const SUBJECT_ID = /^[A-Za-z0-9][A-Za-z0-9_.:@/-]{0,255}$/
// An operation's name, `tool.action` (`Prima.OperationName`): two parts, each
// a lowercase identifier whose underscores join words, at most 63 characters.
const OPERATION = /^([a-z][a-z0-9]*(?:_[a-z0-9]+)*)\.([a-z][a-z0-9]*(?:_[a-z0-9]+)*)$/
const MAX_PART = 63
const isOperation = (name) => {
  const parts = typeof name === "string" && OPERATION.exec(name)
  return Boolean(parts) && parts[1].length <= MAX_PART && parts[2].length <= MAX_PART
}
// `Prima.TinctureWire.request_id?/1`.
const REQUEST_ID = /^req_[A-Za-z0-9_-]{16,64}$/
const MAX_CALL = 2147483647
const ACCENT = /^#[0-9a-f]{6}$/
const LOCALE = /^[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8}){0,7}$/
const TIME_ZONE = /^[A-Za-z][A-Za-z0-9_+-]{0,31}(\/[A-Za-z0-9][A-Za-z0-9_+-]{0,31}){0,2}$/
const APPEARANCE_MODES = ["light", "dark"]
const MAX_SAFE_AREA = 512
const MAX_PERSON_NAME = 128
// A refusal's class, as the server names its classes (`Prima.Refusal`).
const REFUSAL_CLASS = /^[a-z][a-z_]{0,63}$/
// `Prima.Manifest.Tincture.stream_name?/1`.
const STREAM_NAME = /^[a-z][a-z0-9_]{0,62}(\.[a-z][a-z0-9_]{0,62})+$/
const LONE_SURROGATE = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/

const isObject = (value) =>
  value !== null && typeof value === "object" && !Array.isArray(value)

const only = (object, keys) => Object.keys(object).every((key) => keys.includes(key))

// Exactly `keys`, each present once.
const sameKeys = (object, keys) => {
  const present = Object.keys(object).sort()
  const wanted = [...keys].sort()
  return present.length === wanted.length && present.every((key, i) => key === wanted[i])
}

// A string with no lone surrogate: what a string of valid UTF-8 is on the
// server's side.
const isText = (value) => typeof value === "string" && !LONE_SURROGATE.test(value)

// The kind letter of an entry's reference, or null for anything else.
const kindOf = (ref) => {
  const match = typeof ref === "string" && ENTRY_REF.exec(ref)
  return match ? match[1] : null
}

const isTinctureRef = (ref) => kindOf(ref) === "t"

// What `invoke` calls: a reagent's reference.
export const isReagentRef = (ref) => kindOf(ref) === "r"

// A function's canonical name, in WIT's own grammar
// (`Prima.TinctureWire.function_name?/1`): an exported interface's name,
// plain (`api`) or qualified (`model:chat/chat@1.0.0`), then `#`, then the
// function; or a function the world exports itself, alone. A word is
// lower-case or upper-case letters and digits led by a letter, words joined
// by `-`. At most 512 bytes, a ceiling of CYFR's own; the grammar admits
// only ASCII, so its length is its bytes.
const WIT_LABEL = "(?:[a-z][a-z0-9]*|[A-Z][A-Z0-9]*)(?:-(?:[a-z][a-z0-9]*|[A-Z][A-Z0-9]*))*"
const WIT_VERSION = "[0-9]+\\.[0-9]+\\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\\+[0-9A-Za-z.-]+)?"
const FUNCTION_NAME = new RegExp(
  `^(?:(?:${WIT_LABEL}(?::${WIT_LABEL})+/${WIT_LABEL}(?:@${WIT_VERSION})?|${WIT_LABEL})#)?${WIT_LABEL}$`
)
const MAX_FUNCTION_NAME = 512

export const isFunctionName = (name) =>
  typeof name === "string" && name.length <= MAX_FUNCTION_NAME && FUNCTION_NAME.test(name)

const codePointCount = (value) => Array.from(value).length

// A C0 or C1 control character, or DEL.
const isControl = (character) => {
  const code = character.codePointAt(0)
  return code <= 0x1f || (code >= 0x7f && code <= 0x9f)
}

// Text of 1 to `max` code points with no control character.
const isBoundedText = (value, max) =>
  isText(value) && value !== "" && codePointCount(value) <= max && !Array.from(value).some(isControl)

// The number a frame gives an open, a write, a send or a request, which its
// answer carries back (`Prima.TinctureWire.call?/1`).
export const isCall = (call) => Number.isInteger(call) && call >= 1 && call <= MAX_CALL

// The id of a card, or of the thread a frame is bound to, as its stream
// carries it.
export const isItemId = (id) => typeof id === "string" && SUBJECT_ID.test(id)

// A file item's id, `<post id>/<stored name>`, is opaque: a stored name keeps
// every character but C0 controls and DEL, so the wire holds it to a length
// alone, and the shell's lookup says whether it names a file.
const MAX_FILE_ID = 512
const isFileId = (id) => typeof id === "string" && id !== "" && [...id].length <= MAX_FILE_ID

// An answer's picks: at most `MAX_PICKS`, each the place of one of them, so no
// number the two ends read apart is admitted.
const MAX_PICKS = 8
const isPicked = (picked) =>
  Array.isArray(picked) &&
  picked.length <= MAX_PICKS &&
  [...picked].every((place) => Number.isInteger(place) && place >= 0 && place < MAX_PICKS)

// An answer's words: a string of at most `MAX_WORDS` code points, counted as
// the server counts them (Prima.Card.words_max/0), not in UTF-16 units.
const MAX_WORDS = 4096
const isWords = (words) => typeof words === "string" && [...words].length <= MAX_WORDS

// One act on one card: exactly `card` and `act`, with an answer's `question`
// and its `picked`, its `words` or both, or a change's `set`, one or more of
// `CARD_SET_FIELDS`, and its `base`, the card's revision the page read when
// the edit began, which the page gives and the SDK never fills in. What each
// value holds is the shell's to judge.
const isAct = (entry) => {
  if (!isObject(entry) || !isItemId(entry.card)) return false
  switch (entry.act) {
    case "answer":
      return (
        typeof entry.question === "string" &&
        only(entry, ["card", "act", "question", "picked", "words"]) &&
        ("picked" in entry || "words" in entry) &&
        (!("picked" in entry) || isPicked(entry.picked)) &&
        (!("words" in entry) || isWords(entry.words))
      )
    case "dismiss":
      return sameKeys(entry, ["card", "act"])
    case "change":
      return (
        sameKeys(entry, ["card", "act", "set", "base"]) &&
        isObject(entry.set) &&
        Object.keys(entry.set).length > 0 &&
        only(entry.set, CARD_SET_FIELDS) &&
        isRevision(entry.base)
      )
    default:
      return false
  }
}

// A send's acts: a list of one or more, no card named twice, with no count.
// Spread first, so an empty slot, which `every` skips, is read as the
// `undefined` it is sent as.
export const isActs = (acts) =>
  Array.isArray(acts) &&
  acts.length > 0 &&
  [...acts].every(isAct) &&
  new Set(acts.map(({card}) => card)).size === acts.length

// Whether a send of acts is told to Aqua: when any of its acts is, and every
// act is but a change whose `set` holds `params` alone, which starts no turn
// and reaches Aqua only as it reads the card (Prima.TinctureWire.told?/1).
export const told = (acts) =>
  acts.some(({act, set}) => !(act === "change" && isObject(set) && sameKeys(set, ["params"])))

// An open of a card's link: exactly the card, the revision whose text the
// page read the link from, the link and the call. Whether the card's stored
// text holds the link is the shell's to read.
export const isLinkOpen = (args) =>
  isObject(args) &&
  sameKeys(args, ["card", "revision", "url", "call"]) &&
  isItemId(args.card) &&
  isRevision(args.revision) &&
  isText(args.url) &&
  args.url !== "" &&
  isCall(args.call)

// What a request may ask for by its form: an operation's name with an object
// of arguments. Which the shell asks the person for is the shell's.
export const isRequest = (operation, args) =>
  isOperation(operation) && isObject(args)

// What a tincture is opened on: exactly a kind the tinctures accept and an id.
export const isSubject = (subject) =>
  isObject(subject) &&
  sameKeys(subject, ["kind", "id"]) &&
  SUBJECT_KINDS.includes(subject.kind) &&
  typeof subject.id === "string" &&
  SUBJECT_ID.test(subject.id)

export function isFrameId(id) {
  return typeof id === "string" && FRAME_ID.test(id)
}

export function bearer(credential) {
  if (typeof credential !== "string" || credential === "" || /\s/.test(credential)) {
    throw new TypeError("a frame credential is a non-empty string without whitespace")
  }
  return "Bearer " + credential
}

// The JSON body of a `kind` request, from the kind's fields; an invoke whose
// page hears its run's events carries its event token as `ev`; a public
// page's request also names the tincture (`publicIdentity/1`) as `public`.
export function request(kind, fields, publicIdentity = null) {
  let body
  switch (kind) {
    case "invoke":
      body = {v: VERSION, ref: fields.ref, function: fields.function, args: fields.args}
      if (fields.ev !== undefined) body.ev = fields.ev
      break
    case "action":
      body = {v: VERSION, operation: fields.operation, args: fields.args}
      break
    default:
      throw new TypeError("unknown request kind: " + kind)
  }
  if (publicIdentity) body.public = publicIdentity
  return body
}

// A tincture's page opened at its address as a top-level page, as Aqua's
// browser opens one, has no shell and so no frame credential: its requests
// carry no bearer and name the tincture instead, as `public: {athanor,
// publisher, name}`, read from the page's own path
// (`/t/<athanor>/<publisher>/<name>/…`). Aqua's browser answers them as
// Aqua's calls (`Aqua.PageCalls`) and the endpoint admits none. Any other
// path — a private version's `/_s/` path among them — names no identity.
const ATHANOR_SEGMENT = /^@[a-z0-9]+(-[a-z0-9]+)*$/
const PUBLISHER_SEGMENT = /^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$/
const NAME_SEGMENT = /^[a-z0-9]([a-z0-9-]*[a-z0-9])?$/

export function publicIdentity(pathname) {
  if (typeof pathname !== "string") return null
  const [empty, prefix, ...rest] = pathname.split("/")
  if (empty !== "" || prefix !== "t" || rest.length < 3) return null

  let athanor, publisher, name
  try {
    ;[athanor, publisher, name] = rest.slice(0, 3).map(decodeURIComponent)
  } catch (_error) {
    return null
  }

  return ATHANOR_SEGMENT.test(athanor) && PUBLISHER_SEGMENT.test(publisher) && NAME_SEGMENT.test(name)
    ? {athanor, publisher, name}
    : null
}

// A refusal's projection, as a frame may read one: exactly a class, a
// sentence and a stage. Which refusal classes exist is the server's
// (`Prima.Refusal`); the frame reads the class as a name.
const isRefusal = (error) =>
  isObject(error) &&
  sameKeys(error, ["class", "message", "stage"]) &&
  typeof error.class === "string" &&
  error.class !== "" &&
  typeof error.message === "string" &&
  (error.stage === "admission" || error.stage === "execution")

// An answer read back: {ok: true, value} for a result, {ok: false, refusal}
// for a refusal the frame may read, and {ok: false, invalid: true} for
// anything else.
export function decodeAnswer(kind, body) {
  const invalid = {ok: false, invalid: true}
  if (!isObject(body) || body.v !== VERSION || !(kind in ROUTES)) return invalid
  if (sameKeys(body, ["v", "ok", "result"]) && body.ok === true) return {ok: true, value: body.result}
  if (sameKeys(body, ["v", "ok", "error"]) && body.ok === false && isRefusal(body.error)) {
    const {class: cls, message, stage} = body.error
    return {ok: false, refusal: {class: cls, message, stage}}
  }
  return invalid
}

// An answer read as the lines it is (`Prima.TinctureWire.line/1`): one JSON
// object per line, each ended by a newline. A frame's invoke whose run was
// admitted answers a stream of them, every line but the last an event of
// its run and the last the answer, the only line that carries `ok`; any
// other answer is its one object, which reads as a stream of that one line.
// `read(text)` takes the body's next text and answers what each line it
// completes holds, in order: `{event}`, or `{answer}` as `decodeAnswer`
// reads it. `end()` answers what a last line with no newline holds. A line
// that is no JSON object, or one after the answer, reads as an answer that
// is not the wire's.
export function answerLines(kind) {
  let rest = ""
  let answered = false
  const invalid = {answer: {ok: false, invalid: true}}

  const take = (line) => {
    if (answered) return invalid
    let object
    try {
      object = JSON.parse(line)
    } catch (_error) {
      return invalid
    }
    if (!isObject(object)) return invalid
    if (!Object.prototype.hasOwnProperty.call(object, "ok")) return {event: object}
    answered = true
    return {answer: decodeAnswer(kind, object)}
  }

  return {
    read(text) {
      const lines = (rest + text).split("\n")
      rest = lines.pop()
      return lines.map(take)
    },
    end() {
      const line = rest
      rest = ""
      return line === "" ? [] : [take(line)]
    }
  }
}

// ---- links in a card's text ---------------------------------------------------

// The links of a text for a canvas to draw, in order, a repeated one at each
// place, each with its place in the text: `{url, start, end}`, the offsets
// into the string given, so `text.slice(start, end)` is `url` and no two
// overlap. A word is a run of the text between Unicode's White_Space
// characters (U+FEFF is not one), stripped of a leading run of
// `( [ < " '`, cut at its first backslash (which ends a link and never
// starts one), and stripped of a trailing run of `. , ; : ! ? ) ] > " '`; it
// is a link
// when it begins `http://` or `https://` in any case, names a host, and
// holds no userinfo. It is `Prima.Links.of/1`'s grammar for drawing
// alone: the shell opens a card's link only when its own check finds it in
// the card's stored text, so no vector ties the two.
const WORD = /[^\t\n\v\f\r \u0085\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000]+/g
const AFTER_BACKSLASH = /\\[\s\S]*$/
const LEADING = /^[([<"']+/
const TRAILING = /[.,;:!?)\]>"']+$/
const LINK = /^https?:\/\/((?:\[[^\]/]*\]|[^:[\]/?#@]+)(?::[0-9]*)?)(?:[/?#]|$)/i

export function links(text) {
  if (!isText(text)) return []
  const found = []
  const words = new RegExp(WORD)
  for (let match = words.exec(text); match !== null; match = words.exec(text)) {
    const [word] = match
    const {index} = match
    const lead = word.match(LEADING)?.[0].length ?? 0
    const url = word.slice(lead).replace(AFTER_BACKSLASH, "").replace(TRAILING, "")
    if (!LINK.test(url)) continue
    const start = index + lead
    found.push(Object.freeze({url, start, end: start + url.length}))
  }
  return found
}

// ---- a run's events pushed to a page ---------------------------------------

// An invoke's event token (`Prima.TinctureWire.event_token?/1`): what the
// SDK mints for an invoke whose page hears its run's events, 32 lowercase
// hexadecimal digits.
const EVENT_TOKEN = /^[0-9a-f]{32}$/
export const isEventToken = (token) => typeof token === "string" && EVENT_TOKEN.test(token)

// A page in Aqua's browser is answered one object, so its run's events
// reach it apart from the answer: Aqua's browser dispatches each on the
// window of the document that made the invoke as a DOM event of this type
// (`tests/fixtures/browser_frames.json`'s `page_event`), whose detail is the
// JSON text of `{ev, event}`, the invoke's token and one event of its run.
export const PAGE_EVENT = "cyfr:event"

// A page event's detail read back: `{ev, event}`, or null for a detail that
// is no such text.
export function decodePageEvent(detail) {
  if (typeof detail !== "string") return null
  let pushed
  try {
    pushed = JSON.parse(detail)
  } catch (_error) {
    return null
  }
  return isObject(pushed) && sameKeys(pushed, ["ev", "event"]) && isEventToken(pushed.ev) && isObject(pushed.event)
    ? pushed
    : null
}

// ---- the stream connection ---------------------------------------------------

// A tincture's stream connection; a canvas's is `socketPath/1`.
export const SOCKET_PATH = "/_f/v1/socket"

// The WebSocket close codes a stream connection ends with
// (`Prima.TinctureWire.close_code/1`).
export const CLOSE_CODES = Object.freeze({unreadable: 4400, too_big: 1009, replaced: 4409, idle: 1000, closing: 1001})

// The closes after which a frame opens nothing again: the endpoint closed
// the connection for what this frame sent or for a newer connection of the
// same frame, which opening again would only repeat. After any other close
// a canvas's streams open again.
export const FINAL_CLOSE_CODES = Object.freeze([CLOSE_CODES.unreadable, CLOSE_CODES.too_big, CLOSE_CODES.replaced])

// The name of the last event an open stream's handler hears when the
// endpoint ended it with a refusal, its data the refusal's projection.
export const REFUSAL_EVENT = "refusal"

// What a canvas's stream handler hears beside its changes, by the delivery
// contract (`Compendium.Canvas.catalog/1`): its picture is whole
// (`snapshot`), a fresh picture follows (`resync`), it cannot be read now
// (`unavailable`), it is older than its bound (`stale`), or its frame's
// credential no longer covers it (`denied`). The last three, and `live`, `suspended` (its
// frame is hidden, and it opens again once shown, telling nothing) and
// `ended`, are the states a canvas's stream handle is in.
export const DELIVERY_EVENTS = Object.freeze(["snapshot", "resync", "unavailable", "stale", "denied"])
export const STREAM_STATES = Object.freeze(["live", "unavailable", "suspended", "stale", "denied", "ended"])

// Why the endpoint ended a subscription, when its `ended` names a reason
// beside its refusal (`Prima.TinctureWire.ended_reasons/0`): its frame is
// hidden and its credential suspended until it is shown again.
export const ENDED_REASONS = Object.freeze(["frame_suspended"])

// The refusal classes that leave a subscription unanswered: those a request
// is answered with a server error for. A subscription refused with one
// rejects as `unavailable`, as one that got no answer does, and may open if
// asked for again later.
export const NO_ANSWER_CLASSES = Object.freeze([
  "cancelled",
  "corrupt",
  "internal",
  "setup_required",
  "timeout",
  "uncertain",
  "unavailable"
])

// The refusal classes that are a pause, those a request is answered with
// 429 Too Many Requests for: a limit that opens again by itself (a
// frame's request rate, a connection that fell behind). A canvas's stream
// that opened once and is refused with one waits and opens again, as one
// that got no answer does; it is never denied for it.
export const PAUSE_CLASSES = Object.freeze(["rate_limited"])

// The messages a frame sends over its stream connection: a subscription,
// numbered by the frame, under the newest frame credential; and its end.
export function subscribeMessage(sub, credential, stream, subject) {
  return {v: VERSION, type: "subscribe", sub, credential, stream, subject}
}

export function unsubscribeMessage(sub) {
  return {v: VERSION, type: "unsubscribe", sub}
}

// A put of one key of the frame's scope (`frame.state`), numbered by the
// frame, over `base`, the key's revision the edit began on (0 for a key
// never there): `value` any JSON, null removing the key, and `send` whether
// it is a send. The page gives `base`; the SDK never fills it in.
export function putMessage(call, key, value, base, send) {
  return {v: VERSION, type: "put", call, key, value, base, send}
}

// A tell to the scope's other frames that hear `frame.told`.
export function tellMessage(value) {
  return {v: VERSION, type: "tell", value}
}

// The bounds of a put and a tell, the store's (`Arca.FrameState.put/4`) and
// the endpoint's (`Emissary.Web.FrameSocket`): a key is 1 to 128 bytes of
// `[A-Za-z0-9_.:/-]`, past which a put is refused `invalid_argument`; a
// value is at most 3,072 bytes of compact JSON, past which a put is refused
// `too_big` and a tell is dropped. Within them a put or a tell stays under
// the connection's message bound, which closes the connection past it.
export const STATE_KEY = /^[A-Za-z0-9_.:/-]{1,128}$/
export const MAX_STATE_VALUE_BYTES = 3072

// A value as a put or a tell sends it: its compact JSON text, made once at
// the call, so what is checked is what is sent whatever the page does to
// its value afterwards; or null for a value that text does not carry as it
// is given. While it is written, each value in it must be null, a boolean,
// a string, a finite number, a list or a plain object of any realm, and
// written as it stands, no `toJSON` changing it: so NaN, an infinity,
// undefined, a function, a symbol, a bigint, a cycle, a hole in a list or
// any other object anywhere in it is refused, and a text of null is a
// literal null alone, the only value that removes a key. A text holding a
// lone surrogate, which JSON.stringify escapes as \udXXXX and the
// endpoint cannot read, is refused too.
const LONE_ESCAPE = /(?:^|[^\\])(?:\\\\)*\\ud[89a-f][0-9a-f]{2}/
const isPlain = (item) => {
  const prototype = Object.getPrototypeOf(item)
  return prototype === null || Object.getPrototypeOf(prototype) === null
}
const isCarried = (item) =>
  item === null ||
  typeof item === "string" ||
  typeof item === "boolean" ||
  (typeof item === "number" && Number.isFinite(item)) ||
  (typeof item === "object" && (Array.isArray(item) || isPlain(item)))

export function jsonText(value) {
  let carried = true
  // JSON.stringify calls it with each value as it writes it, after any
  // `toJSON`, its holder as `this`.
  function written(key, item) {
    if (item !== this[key] || !isCarried(item)) carried = false
    return item
  }
  let text
  try {
    text = JSON.stringify(value, written)
  } catch (_error) {
    // A cycle, or a bigint.
    return null
  }
  return carried && !LONE_ESCAPE.test(text) ? text : null
}

// Why a put wrote nothing (`Prima.TinctureWire.put_refusals/0`): a `stale`
// one carries the key's revision and, when the key stands, its value.
export const PUT_REFUSALS = Object.freeze([
  "stale",
  "full",
  "too_big",
  "invalid_argument",
  "not_found",
  "archived",
  "rate_limited",
  "unavailable"
])

// A put's answer, by its call: `saved` with the key's revision, or `refused`
// with a reason of `PUT_REFUSALS`, a stale one with the key's revision and
// perhaps its value.
const isPutAnswer = (message) => {
  if (!isCall(message.call)) return false
  if (message.type === "saved") {
    return sameKeys(message, ["v", "type", "call", "revision"]) && isRevision(message.revision)
  }
  if (message.reason === "stale") {
    const keys = "value" in message ? ["v", "type", "call", "reason", "revision", "value"] : ["v", "type", "call", "reason", "revision"]
    return sameKeys(message, keys) && isRevision(message.revision)
  }
  return sameKeys(message, ["v", "type", "call", "reason"]) && PUT_REFUSALS.includes(message.reason)
}

const isEvent = ({stream, subject, id}) =>
  typeof stream === "string" &&
  (subject === null || typeof subject === "string") &&
  (id === null || (Number.isInteger(id) && id >= 0))

// An ISO 8601 time, as the endpoint stamps a picture.
const isTime = (at) => typeof at === "string" && at !== "" && !Number.isNaN(Date.parse(at))

// What the endpoint sends over the stream connection read back: `{ok: true,
// message}` for exactly a `subscribed`, an `event`, a `snapshot` with its
// `at` and perhaps its picture's `revision`, a `stale` with its `at`, a
// `resync` or an `ended`, the last with `error`, a refusal's projection,
// when the endpoint said why, and with `reason` beside it when that is one
// of `ENDED_REASONS`; or a put's answer, `saved` or `refused`, by its call;
// `{ok: false}` for anything else. A subscription's number has a call's
// grammar (`Prima.TinctureWire.subscription?/1`).
export function decodeConnectionMessage(message) {
  if (!isObject(message) || message.v !== VERSION) return {ok: false}
  if (message.type === "saved" || message.type === "refused") {
    return isPutAnswer(message) ? {ok: true, message} : {ok: false}
  }
  if (!isCall(message.sub)) return {ok: false}
  const head = ["v", "type", "sub"]
  let read
  switch (message.type) {
    case "subscribed":
      read = sameKeys(message, head)
      break
    case "event":
      read = sameKeys(message, [...head, "stream", "subject", "id", "data"]) && isEvent(message)
      break
    case "snapshot":
      read =
        isTime(message.at) &&
        (sameKeys(message, [...head, "at"]) || (sameKeys(message, [...head, "at", "revision"]) && isRevision(message.revision)))
      break
    case "stale":
      read = sameKeys(message, [...head, "at"]) && isTime(message.at)
      break
    case "resync":
      read = sameKeys(message, head)
      break
    case "ended":
      read =
        sameKeys(message, head) ||
        (sameKeys(message, [...head, "error"]) && isRefusal(message.error)) ||
        (sameKeys(message, [...head, "error", "reason"]) &&
          isRefusal(message.error) &&
          ENDED_REASONS.includes(message.reason))
      break
    default:
      read = false
  }
  return read ? {ok: true, message} : {ok: false}
}

// The message the frame `frame` posts for `verb`.
export function shellMessage(verb, frame, args = {}) {
  if (!VERBS.includes(verb)) throw new TypeError("unknown shell verb: " + verb)
  return {v: VERSION, verb, frame, args}
}

// A shell message read back: {ok: true, message} or {ok: false, error}.
// A verb that carries anything its arguments do not name — data among
// them — does not decode.
export function decodeShellMessage(message) {
  if (!isObject(message)) return {ok: false, error: "the message must be an object"}
  if (message.v !== VERSION) return {ok: false, error: "the message carries no wire version 1"}
  if (!only(message, ["v", "verb", "frame", "args"])) return {ok: false, error: "unknown field"}
  if (!VERBS.includes(message.verb)) return {ok: false, error: "unknown verb"}
  if (!isFrameId(message.frame)) return {ok: false, error: "frame must be a frame id"}

  const args = message.args === undefined ? {} : message.args
  if (!isObject(args)) return {ok: false, error: "args must be an object"}
  const error = argsError(message.verb, args)
  if (error) return {ok: false, error}

  return {ok: true, message: {v: VERSION, verb: message.verb, frame: message.frame, args}}
}

function argsError(verb, args) {
  const keys = Object.keys(args)
  switch (verb) {
    case "open":
      if ("card" in args) return isLinkOpen(args) ? null : "open names a card, its revision, a link and its call"
      if (!isTinctureRef(args.ref)) return "open names a tincture reference"
      if (!isCall(args.call)) return "open names its call"
      if (keys.length === 2) return null
      return keys.length === 3 && isSubject(args.subject)
        ? null
        : "open's subject is exactly a kind the tinctures accept and an id"
    case "title":
      return keys.length === 1 &&
        typeof args.title === "string" &&
        args.title !== "" &&
        Array.from(args.title).length <= MAX_TITLE
        ? null
        : "title names a title"
    case "credential":
      return keys.length === 1 && typeof args.name === "string" && args.name !== ""
        ? null
        : "credential names a vault entry"
    case "prefs":
      return sameKeys(args, ["document", "call"]) && isObject(args.document) && isCall(args.call)
        ? null
        : "prefs carries exactly a document and its call"
    case "settings":
      if (typeof args.page !== "string" || !PAGE.test(args.page)) return "settings names a page by its key"
      if (sameKeys(args, ["page"])) return null
      return sameKeys(args, ["page", "ref"]) && typeof args.ref === "string" && SUBJECT_ID.test(args.ref)
        ? null
        : "settings names a page by its key, and perhaps a record on it by its id"
    case "request":
      return sameKeys(args, ["operation", "args", "call"]) && isRequest(args.operation, args.args) && isCall(args.call)
        ? null
        : "request carries exactly an operation, its args and its call"
    case "failed":
      return sameKeys(args, ["stage"]) && STAGES.includes(args.stage) ? null : "failed names a stage"
    case "key":
      return sameKeys(args, ["direction"]) && KEY_DIRECTIONS.includes(args.direction)
        ? null
        : "key names a direction, previous or next"
    case "show":
      return sameKeys(args, ["file"]) && isFileId(args.file) ? null : "show names exactly a file by its id"
    case "card":
      return sameKeys(args, ["acts", "call"]) && isActs(args.acts) && isCall(args.call)
        ? null
        : "card carries its acts, one or more on cards each named once, and its call"
    default:
      return keys.length === 0 ? null : verb + " takes no arguments"
  }
}

// ---- a canvas ----------------------------------------------------------------

// The one data route under a canvas open's data path, and the path's
// prefix: a canvas's credential reaches only `<data path>socket`.
const DATA_PREFIX = "/_f/v1/o/"
const SOCKET_ROUTE = "socket"

// A canvas open's data path, the one its page's policy names in
// `connect-src`: `/_f/v1/o/<frame>/`.
export function dataPath(frame) {
  if (!isFrameId(frame)) throw new TypeError("a frame id is 8 to 64 URL-safe characters")
  return DATA_PREFIX + frame + "/"
}

// A canvas open's stream connection, under its data path.
export function socketPath(frame) {
  return dataPath(frame) + SOCKET_ROUTE
}

// A canvas open is `live` (the person's canvas) or `validation` (a new
// version trialled in a hidden frame).
export const MODES = Object.freeze(["live", "validation"])

// Shell to a frame, over its port: a canvas's open, what the shell tells
// it, its answers, the answers to any frame's open and to an app's request,
// and a tincture's subject.
export const TO_FRAME_VERBS = Object.freeze([
  "canvas",
  "posture",
  "covered",
  "installed",
  "state",
  "opened",
  "prefs",
  "requested",
  "decided",
  "subject",
  "card"
])

// What the shell tells a canvas, held as the latest of each and posted
// again after its handshake.
export const TOLD_VERBS = Object.freeze(["posture", "covered", "installed", "state"])

// The shell's answers, each posted once under the call it answers, by the
// verb each answers: any frame's open `opened`; an app's request is answered
// `requested` once the person is asked, then `decided`, or `decided` alone
// when it ended before; a canvas's write `prefs`; and its send of acts
// `card`.
export const ANSWER_OF = Object.freeze({
  open: Object.freeze(["opened"]),
  prefs: Object.freeze(["prefs"]),
  request: Object.freeze(["requested", "decided"]),
  card: Object.freeze(["card"])
})
export const ANSWER_VERBS = Object.freeze([...new Set(Object.values(ANSWER_OF).flat())])

// The answers a frame that is no canvas hears: its open's and its
// request's. Every other answer reaches a canvas frame alone.
export const APP_ANSWERS = Object.freeze([...new Set([...ANSWER_OF.open, ...ANSWER_OF.request])])

// What a page hears through `cyfr.on`: on a canvas what the shell tells
// it and `canvas`, its preferences, appearance and person; on another
// tincture, `subject`, what it was opened on again.
export const CANVAS_EVENTS = Object.freeze(["installed", "posture", "covered", "state", "canvas", "subject"])

const POSTURES = ["desk", "hand"]
const SHELL_STATES = ["live", "frozen"]
const MAX_STREAMS = 64
export const MAX_RECTS = 64
const RECT_KEYS = ["x", "y", "width", "height"]
const MAX_TINCTURES = 512
const MAX_NAME = 128
const MAX_ICON = 16

// The key one declared stream is held under: its name and its subject.
export const pairKey = ({name, subject}) => JSON.stringify([name, subject])

const bounded = (list, max, each) => Array.isArray(list) && list.length <= max && list.every(each)

const isStream = (stream) =>
  isObject(stream) &&
  sameKeys(stream, ["name", "subject"]) &&
  typeof stream.name === "string" &&
  STREAM_NAME.test(stream.name) &&
  (stream.subject === null || isText(stream.subject))

// The streams a canvas version declares: at most 64 distinct pairs of a
// stream name and a subject, a string or null.
const isStreams = (streams) =>
  bounded(streams, MAX_STREAMS, isStream) && new Set(streams.map(pairKey)).size === streams.length

const isRect = (rect) =>
  isObject(rect) &&
  sameKeys(rect, RECT_KEYS) &&
  RECT_KEYS.every((key) => typeof rect[key] === "number" && Number.isFinite(rect[key]) && rect[key] >= 0)

const codePoints = (value) => Array.from(value).length

const isIcon = (icon) =>
  icon === null || (isText(icon) && codePoints(icon) >= 1 && codePoints(icon) <= MAX_ICON)

// One installed tincture: its reference, its name, its emoji or null, and
// whether it is open over the canvas.
const isInstalled = (tincture) =>
  isObject(tincture) &&
  sameKeys(tincture, ["ref", "name", "icon", "open"]) &&
  isTinctureRef(tincture.ref) &&
  isText(tincture.name) &&
  codePoints(tincture.name) >= 1 &&
  codePoints(tincture.name) <= MAX_NAME &&
  isIcon(tincture.icon) &&
  typeof tincture.open === "boolean"

const isRevision = (revision) => Number.isInteger(revision) && revision >= 0

const isPrefs = (prefs) =>
  isObject(prefs) && sameKeys(prefs, ["document", "revision"]) && isObject(prefs.document) && isRevision(prefs.revision)

const SIDES = ["top", "right", "bottom", "left"]

const isSafeAreas = (areas) =>
  isObject(areas) &&
  sameKeys(areas, SIDES) &&
  SIDES.every((side) => Number.isInteger(areas[side]) && areas[side] >= 0 && areas[side] <= MAX_SAFE_AREA)

const isAppearance = (appearance) =>
  isObject(appearance) &&
  sameKeys(appearance, ["mode", "accent", "locale", "time_zone", "safe_areas"]) &&
  APPEARANCE_MODES.includes(appearance.mode) &&
  typeof appearance.accent === "string" &&
  ACCENT.test(appearance.accent) &&
  typeof appearance.locale === "string" &&
  appearance.locale.length <= 64 &&
  LOCALE.test(appearance.locale) &&
  typeof appearance.time_zone === "string" &&
  TIME_ZONE.test(appearance.time_zone) &&
  isSafeAreas(appearance.safe_areas)

const isPerson = (person) =>
  isObject(person) &&
  sameKeys(person, ["name"]) &&
  (person.name === null || isBoundedText(person.name, MAX_PERSON_NAME))

const CANVAS_KEYS = ["mode", "data_path", "streams", "prefs", "appearance", "person"]
const SHARED_CANVAS_KEYS = ["mode", "data_path", "streams", "appearance", "person", "thread"]

// The thread a frame is bound to: its kind, its id and its title.
const isThread = (thread) =>
  isObject(thread) &&
  sameKeys(thread, ["kind", "id", "title"]) &&
  THREAD_KINDS.includes(thread.kind) &&
  isItemId(thread.id) &&
  isBoundedText(thread.title, MAX_TITLE)

// A canvas block, as the handshake reply carries it and the `canvas`
// message's args are: the open's mode, its frame's data path, the
// version's declared streams, the desktop's preferences, appearance
// and person, and, for a frame bound to a thread, that thread. A shared
// thread's carries no preferences: no person's are read or written there.
function canvasError(block, frame) {
  const shared = isObject(block) && isObject(block.thread) && block.thread.kind === "shared"
  const keys = shared ? SHARED_CANVAS_KEYS : isObject(block) && "thread" in block ? [...CANVAS_KEYS, "thread"] : CANVAS_KEYS
  if (!isObject(block) || !sameKeys(block, keys)) {
    return "a canvas is exactly mode, data_path, streams, prefs, appearance and person, and perhaps a thread; a shared thread's has no prefs"
  }
  if ("thread" in block && !isThread(block.thread)) return "a canvas's thread is exactly a kind, an id and a title"
  if (!MODES.includes(block.mode)) return "a canvas's mode is live or validation"
  if (block.data_path !== dataPath(frame)) return "a canvas's data path is its frame's"
  if (!isStreams(block.streams)) {
    return `a canvas names at most ${MAX_STREAMS} distinct streams of name and subject`
  }
  if (!shared && !isPrefs(block.prefs)) return "a canvas's prefs are exactly a document and its revision"
  if (!isAppearance(block.appearance)) {
    return "a canvas's appearance is exactly mode, accent, locale, time_zone and safe_areas"
  }
  if (!isPerson(block.person)) return "a canvas's person is exactly a name, or none"
  return null
}

// An answer's outcome, with a reason exactly when it was refused (the
// refusal's class, or a request's `declined`) and, when it was cancelled,
// perhaps one of `cancelReasons`: an open's and a write's name none.
const isOutcome = (args, outcomes, cancelReasons = []) => {
  if (!outcomes.includes(args.outcome)) return false
  if (args.outcome === "refused") return typeof args.reason === "string" && REFUSAL_CLASS.test(args.reason)
  if (args.outcome === "cancelled") return !("reason" in args) || cancelReasons.includes(args.reason)
  return !("reason" in args)
}

const withReason = (args, keys) => ("reason" in args ? [...keys, "reason"] : keys)

function prefsAnswerError(args) {
  const keys = withReason(args, ["call", "outcome", "document", "revision"])
  return sameKeys(args, keys) &&
    isCall(args.call) &&
    isObject(args.document) &&
    isRevision(args.revision) &&
    isOutcome(args, PREFS_OUTCOMES)
    ? null
    : "prefs is exactly a call, an outcome, a document and its revision, with a reason exactly when refused"
}

// A send's answer: its call and outcome, with the refusal's class and the
// index of the entry refused exactly when refused, the card's standing
// revision exactly when that class is `stale`, and nothing more when
// cancelled.
function cardAnswerError(args) {
  const refused = args.outcome === "refused"
  const stale = refused && args.reason === "stale"
  const keys = stale ? ["call", "outcome", "reason", "at", "revision"] : refused ? ["call", "outcome", "reason", "at"] : ["call", "outcome"]
  return sameKeys(args, keys) &&
    isCall(args.call) &&
    CARD_OUTCOMES.includes(args.outcome) &&
    (!refused || (typeof args.reason === "string" && REFUSAL_CLASS.test(args.reason) && Number.isInteger(args.at) && args.at >= 0)) &&
    (!stale || isRevision(args.revision))
    ? null
    : "card is exactly a call and its outcome, with a reason and the entry refused exactly when refused, and a stale one's revision"
}

function decidedError(args) {
  return sameKeys(args, withReason(args, ["call", "outcome"])) &&
    isCall(args.call) &&
    isOutcome(args, REQUEST_OUTCOMES, REQUEST_CANCEL_REASONS)
    ? null
    : "decided is exactly a call and its outcome, with a reason when refused and perhaps when cancelled"
}

function toFrameArgsError(verb, args, frame) {
  switch (verb) {
    case "canvas":
      return canvasError(args, frame)
    case "posture":
      return sameKeys(args, ["posture"]) && POSTURES.includes(args.posture) ? null : "posture is desk or hand"
    case "covered":
      return sameKeys(args, ["rects"]) && bounded(args.rects, MAX_RECTS, isRect)
        ? null
        : `covered names at most ${MAX_RECTS} rects of x, y, width and height`
    case "installed":
      return sameKeys(args, ["tinctures"]) && bounded(args.tinctures, MAX_TINCTURES, isInstalled)
        ? null
        : `installed names at most ${MAX_TINCTURES} tinctures of ref, name, icon and open`
    case "state":
      return sameKeys(args, ["state"]) && SHELL_STATES.includes(args.state) ? null : "state is live or frozen"
    case "opened":
      return sameKeys(args, withReason(args, ["call", "outcome"])) &&
        isCall(args.call) &&
        isOutcome(args, OPEN_OUTCOMES)
        ? null
        : "opened is exactly a call and its outcome, with a reason exactly when refused"
    case "prefs":
      return prefsAnswerError(args)
    case "requested":
      return sameKeys(args, ["call", "request"]) &&
        isCall(args.call) &&
        typeof args.request === "string" &&
        REQUEST_ID.test(args.request)
        ? null
        : "requested is exactly a call and its request's id"
    case "decided":
      return decidedError(args)
    case "subject":
      return isSubject(args) ? null : "subject is exactly a kind and an id"
    case "card":
      return cardAnswerError(args)
    default:
      return "unknown verb"
  }
}

// A message the shell posts a frame read back: `{ok: true, message}` for
// exactly `{v, verb, frame, args}` the wire takes, `{ok: false, error}` for
// anything else.
export function decodeToFrame(message) {
  if (!isObject(message)) return {ok: false, error: "the message must be an object"}
  if (!sameKeys(message, ["v", "verb", "frame", "args"])) {
    return {ok: false, error: "the message is v, verb, frame and args"}
  }
  if (message.v !== VERSION) return {ok: false, error: "the message carries no wire version 1"}
  if (!TO_FRAME_VERBS.includes(message.verb)) return {ok: false, error: "unknown verb"}
  if (!isFrameId(message.frame)) return {ok: false, error: "frame must be a frame id"}
  if (!isObject(message.args)) return {ok: false, error: "args must be an object"}

  const error = toFrameArgsError(message.verb, message.args, message.frame)
  if (error) return {ok: false, error}
  return {ok: true, message: {v: VERSION, verb: message.verb, frame: message.frame, args: message.args}}
}

// The message the bridge posts a frame for `verb`; one the wire refuses
// throws, with a sentence that names no value it carries.
export function toFrameMessage(verb, frame, args) {
  const message = {v: VERSION, verb, frame, args}
  const decoded = decodeToFrame(message)
  if (!decoded.ok) throw new TypeError("not a message to a frame: " + decoded.error)
  return message
}

// The shell's reply to a tincture frame's handshake read back: `{ok: true,
// credential, subject}`, the subject null when it was opened on none, or
// `{ok: false, error}`.
export function decodeFrameHandshake(reply) {
  if (!isObject(reply) || typeof reply.credential !== "string" || reply.credential === "") {
    return {ok: false, error: "a frame's handshake carries the frame credential"}
  }
  if (sameKeys(reply, ["credential"])) return {ok: true, credential: reply.credential, subject: null}
  if (sameKeys(reply, ["credential", "subject"]) && isSubject(reply.subject)) {
    return {ok: true, credential: reply.credential, subject: reply.subject}
  }
  return {ok: false, error: "a frame's handshake is exactly a credential and a subject"}
}

// The shell's reply to a canvas frame's handshake read back, for the frame
// `frame`: `{ok: true, credential, canvas}` for exactly a credential and a
// canvas block, `{ok: false, error}` for anything else.
export function decodeCanvasHandshake(reply, frame) {
  if (!isFrameId(frame)) return {ok: false, error: "frame must be a frame id"}
  if (!isObject(reply) || !sameKeys(reply, ["credential", "canvas"])) {
    return {ok: false, error: "a canvas's handshake is exactly credential and canvas"}
  }
  if (typeof reply.credential !== "string" || reply.credential === "") {
    return {ok: false, error: "a canvas's handshake carries the frame credential"}
  }
  const error = canvasError(reply.canvas, frame)
  if (error) return {ok: false, error}
  return {ok: true, credential: reply.credential, canvas: reply.canvas}
}
