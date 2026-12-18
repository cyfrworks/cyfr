// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {describe, test} from "node:test"

import {
  BEARER_HEADER,
  CLOSE_CODES,
  FINAL_CLOSE_CODES,
  NO_ANSWER_CLASSES,
  PAUSE_CLASSES,
  PUT_REFUSALS,
  REQUEST_CANCEL_REASONS,
  REQUEST_OUTCOMES,
  ROUTES,
  SOCKET_PATH,
  STAGES,
  TO_FRAME_VERBS,
  VERBS,
  CANVAS_VERBS,
  VERSION,
  SUBJECT_KINDS,
  THREAD_KINDS,
  answerLines,
  bearer,
  dataPath,
  decodeAnswer,
  decodeCanvasHandshake,
  decodeConnectionMessage,
  decodePageEvent,
  decodeShellMessage,
  decodeToFrame,
  isEventToken,
  isActs,
  isFunctionName,
  isLinkOpen,
  isReagentRef,
  isSubject,
  links,
  publicIdentity,
  putMessage,
  request,
  shellMessage,
  socketPath,
  subscribeMessage,
  tellMessage,
  toFrameMessage,
  told,
  unsubscribeMessage
} from "../../js/sdk/wire.js"
// `fixture` is tests/fixtures/tincture_wire.json, which Prima's test reads
// too: its shell, shell_invalid and canvas sections are held here.
import {credentialOf, fixture} from "./support.mjs"

// The reference grammar and the tincture URL grammar, which Prima's and the
// CLI's tests read too.
const references = JSON.parse(
  readFileSync(new URL("../../../../../tests/fixtures/entry_refs.json", import.meta.url), "utf8")
)
const tinctureUrls = references.tincture_urls

describe("the wire agrees with the fixture", () => {
  test("version, bearer header and routes", () => {
    assert.equal(VERSION, fixture.version)
    assert.equal(BEARER_HEADER, fixture.bearer_header)
    assert.deepEqual({...ROUTES}, fixture.routes)
    assert.deepEqual([...VERBS].sort(), [...new Set(fixture.shell.map((vector) => vector.verb))].sort())
    assert.deepEqual([...CANVAS_VERBS], fixture.canvas.verbs)
    assert.ok(CANVAS_VERBS.every((verb) => VERBS.includes(verb)))
  })

  test("every request body is the one the SDK builds, under the fixture's bearer", () => {
    for (const {kind, headers, body} of fixture.requests) {
      const fields =
        kind === "invoke" ? {ref: body.ref, function: body.function, args: body.args} : {operation: body.operation, args: body.args}

      assert.deepEqual(request(kind, fields), body, kind)
      assert.equal(bearer(credentialOf(headers.authorization)), headers.authorization)
    }
  })

  test("a public page's invoke that hears its run is the one the SDK builds, its token as ev", () => {
    const {kind, headers, body} = fixture.public_request
    const {ref, function: fn, args, ev, public: identity} = body
    assert.deepEqual(headers, {})
    assert.ok(isEventToken(ev))
    assert.deepEqual(request(kind, {ref, function: fn, args, ev}, identity), body)
    assert.equal("ev" in request(kind, {ref, function: fn, args}, identity), false)
    for (const bad of [ev.toUpperCase(), ev + "0", ev.slice(1), "", 7, null]) assert.equal(isEventToken(bad), false, String(bad))
  })

  test("a page event's detail reads back as its token and its event, and nothing else does", () => {
    const ev = fixture.public_request.body.ev
    const event = fixture.streams[0].events[1]
    assert.deepEqual(decodePageEvent(JSON.stringify({ev, event})), {ev, event})
    for (const bad of [
      {ev, event},
      "not json",
      JSON.stringify([ev, event]),
      JSON.stringify({ev}),
      JSON.stringify({ev, event, more: 1}),
      JSON.stringify({ev: "x", event}),
      JSON.stringify({ev, event: [event]}),
      JSON.stringify({ev, event: null})
    ]) {
      assert.equal(decodePageEvent(bad), null, JSON.stringify(bad))
    }
  })

  test("every answer reads back", () => {
    for (const {kind, body} of fixture.answers) {
      assert.deepEqual(decodeAnswer(kind, body), {ok: true, value: body.result}, kind)
    }
  })

  test("every stream reads back as its events and its answer, however its text arrives", () => {
    for (const {why, kind, body, events, answer} of fixture.streams) {
      for (let at = 0; at <= body.length; at++) {
        const lines = answerLines(kind)
        const items = [...lines.read(body.slice(0, at)), ...lines.read(body.slice(at)), ...lines.end()]
        assert.deepEqual(items, [...events.map((event) => ({event})), {answer: decodeAnswer(kind, answer)}], why)
      }
    }

    // One answer object reads as a stream of its one line.
    for (const {kind, body} of fixture.answers) {
      const lines = answerLines(kind)
      assert.deepEqual([...lines.read(JSON.stringify(body)), ...lines.end()], [{answer: {ok: true, value: body.result}}])
    }

    // A line that is no object, an empty one, or one after the answer is no answer of the wire's.
    const [{kind, body}] = fixture.streams
    const invalid = {answer: {ok: false, invalid: true}}
    for (const bad of ["[]\n", "\n", "not json\n"]) assert.deepEqual(answerLines(kind).read(bad), [invalid], bad)
    assert.deepEqual(answerLines(kind).read(body + body).at(-1), invalid)
  })

  test("the refusal reads back as its projection, never its reason", () => {
    const {kind, refusal, body} = fixture.refusal
    const decoded = decodeAnswer(kind, body)

    assert.deepEqual(decoded, {
      ok: false,
      refusal: {class: refusal.class, message: refusal.message, stage: refusal.stage}
    })
  })

  test("every shell message decodes, and is the one the SDK builds", () => {
    for (const {verb, message} of fixture.shell) {
      assert.deepEqual(decodeShellMessage(message), {ok: true, message}, verb)
      assert.deepEqual(shellMessage(verb, message.frame, message.args), message, verb)
    }
  })
})

describe("an entry's reference and a function's name", () => {
  const [{message: openMessage}] = fixture.shell.filter(({verb}) => verb === "open")
  const opens = (ref) => decodeShellMessage({...openMessage, args: {...openMessage.args, ref}}).ok

  test("one pattern reads the kind's letter: invoke takes r, open takes t", () => {
    assert.equal(isReagentRef("r:local.x:1.0.0"), true)
    for (const ref of ["c:local.x", "tincture:local.x", "reagent:local.x:1.0.0", "t:local.x", "local.x"]) {
      assert.equal(isReagentRef(ref), false, ref)
    }
    assert.equal(opens("t:local.x"), true)
    for (const ref of ["tincture:local.x", "r:local.x", "c:local.x"]) assert.equal(opens(ref), false, ref)
  })

  test("every valid reference of entry_refs.json is taken by its kind, and none that leads with another kind", () => {
    const valid = references.cases.filter((c) => c.valid)
    assert.ok(valid.some((c) => c.kind === "r") && valid.some((c) => c.kind === "t"))
    for (const {ref, kind} of valid) {
      assert.equal(isReagentRef(ref), kind === "r", ref)
      assert.equal(opens(ref), kind === "t", ref)
    }
    // What the server reads past the letter is its own; a reference that
    // does not lead with r: or t: is refused here already.
    const otherKinds = references.cases.filter((c) => !c.valid && !/^[rt]:/.test(c.ref))
    assert.ok(otherKinds.some(({ref}) => ref.startsWith("c:")) && otherKinds.some(({ref}) => ref.startsWith("tincture:")))
    for (const {ref} of otherKinds) {
      assert.equal(isReagentRef(ref), false, ref)
      assert.equal(opens(ref), false, ref)
    }
  })

  test("a function's name is the canonical one tincture_wire.json pins", () => {
    const {valid, invalid} = fixture.function_names
    for (const name of valid) assert.equal(isFunctionName(name), true, name)
    for (const name of invalid) assert.equal(isFunctionName(name), false, JSON.stringify(name))
    assert.equal(isFunctionName(null), false)
  })

  test("a subject's kinds are the manifest's", () => {
    assert.deepEqual([...SUBJECT_KINDS], ["run", "thread", "schedule", "entry", "file"])
    assert.equal(isSubject({kind: "entry", id: "r:local.weather:1.0.0"}), true)
    assert.equal(isSubject({kind: "reagent", id: "r:local.weather:1.0.0"}), false)
  })
})

describe("the stream connection agrees with the fixture", () => {
  const connection = fixture.connection

  test("a tincture's path, and the classes that leave a subscription unanswered or paused", () => {
    assert.equal(SOCKET_PATH, connection.paths.tincture)
    assert.deepEqual([...NO_ANSWER_CLASSES], fixture.stream_rejections.no_answer_classes)
    assert.ok(Object.isFrozen(NO_ANSWER_CLASSES))
    assert.deepEqual([...PAUSE_CLASSES], fixture.stream_rejections.pause_classes)
    assert.ok(Object.isFrozen(PAUSE_CLASSES))
  })

  test("every message the frame sends is the one its encoder writes", () => {
    assert.ok(connection.from_frame.some(({type}) => type === "unsubscribe"))
    for (const message of connection.from_frame) {
      const built =
        message.type === "subscribe"
          ? subscribeMessage(message.sub, message.credential, message.stream, message.subject)
          : unsubscribeMessage(message.sub)
      assert.deepEqual(built, message, message.type)
      assert.deepEqual(Object.keys(built), Object.keys(message), message.type)
    }
  })

  test("every answer of the endpoint decodes, and every refusal ending a subscription with it", () => {
    const answers = [...connection.to_frame, ...fixture.stream_rejections.cases.map(({answer}) => answer).filter(Boolean)]
    assert.deepEqual([...new Set(answers.map(({type}) => type))].sort(), ["ended", "event", "subscribed"])
    for (const message of answers) {
      assert.deepEqual(decodeConnectionMessage(message), {ok: true, message}, JSON.stringify(message))
    }
  })

  test("what the frame sends, and an answer the wire does not shape, do not decode", () => {
    const [subscribed] = connection.to_frame
    const event = connection.to_frame.find(({type}) => type === "event")
    const ended = connection.to_frame.find(({error}) => error)
    const refused = [
      ...connection.from_frame,
      ...connection.refused.map(({message}) => message),
      null,
      "subscribed",
      {...subscribed, v: 2},
      {...subscribed, sub: 0},
      {...subscribed, sub: "1"},
      {...subscribed, extra: 1},
      {...event, id: -1},
      {...event, id: "1"},
      {...event, subject: 7},
      {v: 1, type: "event", sub: 1, stream: "runs.changes", subject: null, id: null},
      {...ended, error: {...ended.error, stage: "elsewhere"}},
      {...ended, error: {class: ended.error.class, message: ended.error.message}},
      {...ended, error: null}
    ]
    for (const message of refused) {
      assert.deepEqual(decodeConnectionMessage(message), {ok: false}, JSON.stringify(message))
    }
  })
})

describe("a scope's state and tells agree with the fixture", () => {
  const state = fixture.state

  test("every put and tell the frame sends is the one its encoder writes", () => {
    assert.deepEqual([...new Set(state.from_frame.map(({type}) => type))].sort(), ["put", "tell"])
    for (const message of state.from_frame) {
      const built =
        message.type === "put"
          ? putMessage(message.call, message.key, message.value, message.base, message.send)
          : tellMessage(message.value)
      assert.deepEqual(built, message, message.type)
      assert.deepEqual(Object.keys(built), Object.keys(message), message.type)
    }
  })

  test("a put's every answer, both streams' items and each picture's snapshot decode", () => {
    assert.deepEqual([...PUT_REFUSALS], state.put_refusals)
    const reasons = new Set(state.to_frame.filter(({type}) => type === "refused").map(({reason}) => reason))
    assert.deepEqual([...reasons].sort(), [...PUT_REFUSALS].sort())
    for (const message of state.to_frame) {
      assert.deepEqual(decodeConnectionMessage(message), {ok: true, message}, JSON.stringify(message))
    }

    const streams = new Set(state.to_frame.filter(({type}) => type === "event").map(({stream}) => stream))
    assert.deepEqual([...streams].sort(), ["frame.state", "frame.told"])
    // An empty picture's snapshot still carries its revision.
    const empty = state.to_frame.filter(
      ({type, sub}) => type === "snapshot" && !state.to_frame.some((m) => m.type === "event" && m.sub === sub)
    )
    assert.ok(empty.some(({revision}) => Number.isInteger(revision)))
  })

  test("a stale put names the key's revision, and its value only while the key stands", () => {
    const stale = state.to_frame.filter(({reason}) => reason === "stale")
    assert.ok(stale.some((m) => "value" in m) && stale.some((m) => !("value" in m) && m.revision === 0))

    const [withValue] = stale.filter((m) => "value" in m)
    const refused = [
      {...withValue, revision: undefined},
      {...withValue, revision: -1},
      {v: 1, type: "refused", call: 3, reason: "stale"},
      {v: 1, type: "refused", call: 4, reason: "full", revision: 3},
      {v: 1, type: "refused", call: 4, reason: "busy"},
      {v: 1, type: "refused", call: 0, reason: "full"},
      {v: 1, type: "saved", call: 1},
      {v: 1, type: "saved", call: 1, revision: 2, sub: 1},
      {v: 1, type: "snapshot", sub: 1, at: "2026-12-10T09:31:00.500000Z", revision: -1}
    ]
    for (const message of refused) {
      assert.deepEqual(decodeConnectionMessage(message), {ok: false}, JSON.stringify(message))
    }
  })
})

describe("a shared thread's canvas agrees with the fixture", () => {
  const shared = fixture.shared

  test("its handshake reads back, carrying no prefs, and the refused ones are refused", () => {
    assert.ok(THREAD_KINDS.includes("shared"))
    for (const {frame, reply} of shared.handshake.valid) {
      assert.equal("prefs" in reply.canvas, false)
      assert.deepEqual(decodeCanvasHandshake(reply, frame), {ok: true, credential: reply.credential, canvas: reply.canvas})
    }
    for (const {why, frame, reply} of shared.handshake.invalid) {
      assert.equal(decodeCanvasHandshake(reply, frame).ok, false, why)
    }
  })

  test("its cards.changes decode, card, thread and reset items alone, the thread at work with no one", () => {
    for (const message of shared.cards_changes) {
      assert.deepEqual(decodeConnectionMessage(message), {ok: true, message}, JSON.stringify(message))
    }
    const items = shared.cards_changes.filter(({type}) => type === "event").map(({data}) => data)
    assert.deepEqual([...new Set(items.map(({kind}) => kind))].sort(), ["card", "reset", "thread"])
    for (const thread of items.filter(({kind}) => kind === "thread")) assert.deepEqual(thread.at_work, [])
  })
})

describe("a card's change and its link agree with the fixture", () => {
  test("every change names its base, and one without it is no act", () => {
    const changes = fixture.shell
      .filter(({verb}) => verb === "card")
      .flatMap(({message}) => message.args.acts)
      .filter(({act}) => act === "change")
    assert.ok(changes.length > 0)
    for (const change of changes) {
      assert.ok(Number.isInteger(change.base) && change.base >= 0, JSON.stringify(change))
      const {base: _base, ...without} = change
      assert.equal(isActs([without]), false)
      assert.equal(isActs([change]), true)
    }
  })

  test("a stale answer carries the revision that stands", () => {
    const stale = fixture.canvas.to_frame.valid.filter(({message}) => message.args.reason === "stale")
    assert.equal(stale.length, 1)
    assert.ok(Number.isInteger(stale[0].message.args.revision))
  })

  test("an open of a card's link decodes, and the refused ones are refused", () => {
    const opens = fixture.shell.filter(({verb, message}) => verb === "open" && "card" in message.args)
    assert.ok(opens.length > 0)
    for (const {message} of opens) {
      assert.ok(isLinkOpen(message.args))
      assert.deepEqual(
        links(message.args.url).map(({url}) => url),
        [message.args.url]
      )
    }
    const refused = fixture.shell_invalid.filter(({message}) => message?.verb === "open")
    assert.ok(refused.some(({why}) => why === "an open naming both a tincture and a card's link"))
    for (const {why, message} of refused) assert.equal(decodeShellMessage(message).ok, false, why)
  })
})

describe("the delivery contract's messages agree with the fixture", () => {
  const delivery = fixture.delivery

  test("every message the endpoint sends a canvas-readable stream decodes", () => {
    assert.deepEqual(
      [...new Set(delivery.to_frame.map(({type}) => type))].sort(),
      ["ended", "event", "resync", "snapshot", "stale", "subscribed"]
    )
    for (const message of delivery.to_frame) {
      assert.deepEqual(decodeConnectionMessage(message), {ok: true, message}, JSON.stringify(message))
    }
  })

  test("a delivery message the wire does not shape does not decode", () => {
    for (const {why, message} of delivery.refused) {
      assert.deepEqual(decodeConnectionMessage(message), {ok: false}, why)
    }
  })

  test("the close codes are the connection's, and the final ones the fixture's", () => {
    assert.deepEqual({...CLOSE_CODES}, fixture.connection.close_codes)
    assert.deepEqual(
      [...FINAL_CLOSE_CODES],
      fixture.connection.final_close_codes.map((reason) => fixture.connection.close_codes[reason])
    )
  })
})

describe("the canvas's part of the wire agrees with the fixture", () => {
  const {canvas} = fixture

  test("every shell message the fixture refuses is refused", () => {
    assert.ok(fixture.shell_invalid.length > 0)
    for (const {why, message} of fixture.shell_invalid) {
      assert.equal(decodeShellMessage(message).ok, false, why)
    }
  })

  test("a send is told to Aqua unless its every act changes params alone, as the fixture says of each", () => {
    const sends = fixture.shell.filter(({verb}) => verb === "card")
    assert.deepEqual([...new Set(sends.map((send) => send.told))].sort(), [false, true])
    for (const {told: isTold, message} of sends) {
      assert.equal(told(message.args.acts), isTold, JSON.stringify(message.args.acts))
    }
  })

  test("a failure's stages are the fixture's", () => {
    assert.deepEqual([...STAGES], canvas.stages)
  })

  test("every handshake reply reads back as its credential and canvas block", () => {
    assert.ok(canvas.handshake.valid.length > 0)
    for (const {frame, reply} of canvas.handshake.valid) {
      assert.deepEqual(decodeCanvasHandshake(reply, frame), {ok: true, credential: reply.credential, canvas: reply.canvas})
    }
  })

  test("every handshake reply the fixture refuses is refused", () => {
    assert.ok(canvas.handshake.invalid.length > 0)
    for (const {why, frame, reply} of canvas.handshake.invalid) {
      assert.equal(decodeCanvasHandshake(reply, frame).ok, false, why)
    }
  })

  test("every message to a canvas decodes, and is the one the bridge builds", () => {
    const verbs = new Set()
    for (const {message} of canvas.to_frame.valid) {
      verbs.add(message.verb)
      assert.deepEqual(decodeToFrame(message), {ok: true, message}, message.verb)
      assert.deepEqual(toFrameMessage(message.verb, message.frame, message.args), message, message.verb)
    }
    assert.deepEqual([...verbs].sort(), [...TO_FRAME_VERBS].sort())
  })

  test("every message to a canvas the fixture refuses is refused, and never built", () => {
    assert.ok(canvas.to_frame.invalid.length > 0)
    // The encoder builds the envelope itself, so only a row whose envelope
    // is the wire's (v 1, verb, frame and args) is one it could be asked for.
    let built = 0
    for (const {why, message} of canvas.to_frame.invalid) {
      assert.equal(decodeToFrame(message).ok, false, why)
      const envelope =
        message !== null &&
        typeof message === "object" &&
        !Array.isArray(message) &&
        message.v === VERSION &&
        Object.keys(message).sort().join() === "args,frame,v,verb"
      if (envelope) {
        built += 1
        assert.throws(() => toFrameMessage(message.verb, message.frame, message.args), TypeError, why)
      }
    }
    assert.ok(built > 0)
  })

  test("a request's outcomes and the reasons a cancelled one names are the fixture's decided answers'", () => {
    const decided = canvas.to_frame.valid.map(({message}) => message).filter(({verb}) => verb === "decided")
    assert.deepEqual([...new Set(decided.map(({args}) => args.outcome))].sort(), [...REQUEST_OUTCOMES].sort())
    assert.deepEqual(
      [...new Set(decided.filter(({args}) => args.outcome === "cancelled" && "reason" in args).map(({args}) => args.reason))].sort(),
      [...REQUEST_CANCEL_REASONS].sort()
    )
  })

  test("the canvas block a handshake carries is the canvas message's args", () => {
    for (const {frame, reply} of canvas.handshake.valid) {
      assert.equal(decodeToFrame(toFrameMessage("canvas", frame, reply.canvas)).ok, true)
    }
  })

  test("a canvas open's data path and stream connection are the fixture's", () => {
    for (const row of canvas.paths.valid) {
      assert.equal(dataPath(row.frame), row.data_path)
      assert.equal(socketPath(row.frame), row.socket_path)
    }
  })

  // The page's path, which also names the asset credential, is the
  // server's alone; the frame id is the part of a path the SDK builds.
  test("a frame id the fixture refuses has no data path", () => {
    const refused = canvas.paths.invalid.filter(({why}) => why.includes("frame id"))
    assert.equal(refused.length, 2)
    for (const {why, frame} of refused) {
      assert.throws(() => dataPath(frame), TypeError, why)
      assert.throws(() => socketPath(frame), TypeError, why)
    }
  })
})

describe("what does not decode", () => {
  const frame = fixture.shell[0].message.frame

  test("an answer at another version, with an extra field, or of the wrong kind", () => {
    const [invoke] = fixture.answers
    assert.equal(decodeAnswer("invoke", {...invoke.body, v: 2}).invalid, true)
    assert.equal(decodeAnswer("invoke", {...invoke.body, extra: 1}).invalid, true)
    assert.equal(decodeAnswer("subscribe", invoke.body).invalid, true)
    assert.equal(decodeAnswer("invoke", "nope").invalid, true)
  })

  test("a verb carrying data", () => {
    for (const verb of ["ready", "close"]) {
      const decoded = decodeShellMessage({v: 1, verb, frame, args: {payload: {secret: 1}}})
      assert.equal(decoded.ok, false, verb)
    }

    assert.equal(
      decodeShellMessage({v: 1, verb: "credential", frame, args: {name: "api", value: "s3cret"}}).ok,
      false
    )

    assert.equal(
      decodeShellMessage({v: 1, verb: "title", frame, args: {title: "t", data: [1, 2]}}).ok,
      false
    )

    assert.equal(
      decodeShellMessage({v: 1, verb: "ready", frame, args: {}, payload: {input: 1}}).ok,
      false
    )
  })

  test("a data request posted as a verb, an old bridge request, a bad frame or version", () => {
    assert.equal(decodeShellMessage({v: 1, verb: "invoke", frame, args: {}}).ok, false)
    assert.equal(
      decodeShellMessage({type: "cyfr:request", action: "invoke", id: "req_1", payload: {}}).ok,
      false
    )
    assert.equal(decodeShellMessage({v: 1, verb: "ready", frame: "short", args: {}}).ok, false)
    assert.equal(decodeShellMessage({v: 2, verb: "ready", frame, args: {}}).ok, false)
    assert.equal(decodeShellMessage({v: 1, verb: "open", frame, args: {ref: "c:local.x"}}).ok, false)
    assert.equal(
      decodeShellMessage({v: 1, verb: "title", frame, args: {title: "x".repeat(121)}}).ok,
      false
    )
    for (const args of [{}, {name: ""}, {name: 7}]) {
      assert.equal(decodeShellMessage({v: 1, verb: "credential", frame, args}).ok, false)
    }
  })

  test("no verb raises a frame: focus is no verb", () => {
    assert.equal(decodeShellMessage({v: 1, verb: "focus", frame, args: {}}).ok, false)
    assert.throws(() => shellMessage("focus", frame))
  })

  test("press, grant and ask are no verb, refused as any unknown verb is, and request is none of a canvas's", () => {
    for (const verb of ["press", "grant", "ask"]) {
      const refused = fixture.shell_invalid.filter(({message}) => message.verb === verb)
      assert.equal(refused.length, 1, verb)
      assert.deepEqual(decodeShellMessage(refused[0].message), {ok: false, error: "unknown verb"}, verb)
      assert.throws(() => shellMessage(verb, frame), TypeError, verb)
    }
    assert.ok(!CANVAS_VERBS.includes("request"))
  })

  test("a credential that is empty or carries whitespace is no bearer", () => {
    assert.throws(() => bearer(""))
    assert.throws(() => bearer("a b"))
  })
})

describe("a public page's identity", () => {
  test("is every public vector's tincture, read from its path and from a page under it", () => {
    assert.ok(tinctureUrls.public.length > 0)

    for (const {athanor, publisher, name, path} of tinctureUrls.public) {
      assert.deepEqual(publicIdentity(path), {athanor, publisher, name}, path)
      assert.deepEqual(publicIdentity(`${path}/index.html`), {athanor, publisher, name}, path)
    }
  })

  test("is none for any served-file vector, whatever it parses as", () => {
    assert.ok(tinctureUrls.served.length > 0)

    for (const {path} of tinctureUrls.served) {
      assert.equal(publicIdentity(path), null, path)
    }
  })

  test("is decoded: an escaped athanor and a publisher with dots", () => {
    assert.deepEqual(publicIdentity("/t/%40alice/stripe.com/pay-desk"), {
      athanor: "@alice",
      publisher: "stripe.com",
      name: "pay-desk"
    })
  })

  test("is none for any other path, a bare athanor segment included", () => {
    for (const path of [
      "/t/home/local/weather",
      "/t/@home/local",
      "/t//local/weather",
      "/t/@home/Local/weather",
      "/t/@home/local/../weather",
      "/t/%E0%A4%A/local/weather",
      "/tinctures",
      "/",
      null
    ]) {
      assert.equal(publicIdentity(path), null, String(path))
    }
  })

  test("travels in the body as public, beside the kind's fields", () => {
    const identity = {athanor: "@home", publisher: "local", name: "weather"}
    const [invoke] = fixture.requests

    assert.deepEqual(
      request("invoke", {ref: invoke.body.ref, function: invoke.body.function, args: invoke.body.args}, identity),
      {...invoke.body, public: identity}
    )
  })
})
