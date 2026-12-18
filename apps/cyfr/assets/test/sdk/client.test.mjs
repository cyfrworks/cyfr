// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {afterEach, describe, test} from "node:test"

import {CyfrError, createClient} from "../../js/sdk/client.js"
import {
  ANSWER_OF,
  CANVAS_VERBS,
  CREDENTIAL,
  HANDSHAKE,
  PAGE_EVENT,
  SOCKET_PATH,
  credentialClosed,
  toFrameMessage
} from "../../js/sdk/wire.js"
import {credentialOf, eventually, fixture, frameWindow, nextMessage, stubServer, stubSockets} from "./support.mjs"

// The JSON form of a reagent's functions, which Prima, the runner and the
// CLI read too: what the page sends and reads back follows its cases.
const jsonForm = JSON.parse(readFileSync(new URL("../../../../../tests/fixtures/json_form.json", import.meta.url), "utf8"))

// How Aqua's browser hands a page its run's events, which its driver's
// tests read too.
const frames = JSON.parse(readFileSync(new URL("../../../../../tests/fixtures/browser_frames.json", import.meta.url), "utf8"))
// Links in prose and their places, which Prima.Links.places/1 answers too.
const proseLinks = JSON.parse(readFileSync(new URL("../../../../../tests/fixtures/prose_links.json", import.meta.url), "utf8"))

const FRAME = "frm_01a09fee2e4f"
const CREDENTIAL_VALUE = credentialOf(fixture.requests[0].headers.authorization)

const cleanups = []
afterEach(async () => {
  for (const cleanup of cleanups.splice(0)) await cleanup()
})

// A frame's SDK against a stub endpoint answering each route from the
// fixture, and its stream connection answering each subscription with
// `streams` (`stubSockets`). `handshake()` plays the shell: it posts the
// handshake from the parent window and the credential over the port, and
// answers the shell's end of the port.
async function frameClient({
  answer,
  streams = fixtureStreams,
  opens,
  socketFn,
  framed = true,
  pathname,
  handshakeTimeoutMs,
  fetchFn = fetch
} = {}) {
  const server = await stubServer(answer || fixtureAnswer)
  cleanups.push(server.close)
  const endpoint = stubSockets({answer: streams, opens})
  const win = frameWindow({framed, pathname})
  const {api, onWindowMessage, onPageError, onKeydown, onPageEvent} = createClient({
    win,
    fetchFn,
    socketFn: socketFn || endpoint.socketFn,
    base: server.base,
    handshakeTimeoutMs
  })

  const handshake = ({source = win.parent, frame = FRAME, credential = CREDENTIAL_VALUE} = {}) => {
    const channel = new MessageChannel()
    cleanups.push(() => channel.port1.close())
    onWindowMessage({source, data: {v: 1, type: HANDSHAKE, frame}, ports: [channel.port2]})
    channel.port1.postMessage({v: 1, type: CREDENTIAL, frame, credential})
    return channel.port1
  }

  return {api, onWindowMessage, onPageError, onKeydown, onPageEvent, handshake, server, win, sockets: endpoint.sockets, sent: endpoint.sent}
}

const route = (url) => Object.entries(fixture.routes).find(([, path]) => path === url)?.[0]

// A private version's page, which names no public tincture.
const PRIVATE_PATH = "/_s/SFMyNTY.c2lnbmVkLWFzc2V0/local/weather/1.0.0/index.html"

function fixtureAnswer(request) {
  return {body: fixture.answers.find((vector) => vector.kind === route(request.url)).body}
}

// The fixture's stream connection: what the frame sends, what the endpoint
// answers and what the page's handler hears of it.
const CONNECTION = fixture.connection
const SUBJECT = CONNECTION.from_frame[0].subject

// The events of the fixture's first subscription, as its handler hears
// them, but for its last, the refusal it ended with.
const EVENTS = CONNECTION.heard[0].events.filter(({event}) => event !== "refusal")

// The endpoint answering each subscription: it opens, carries EVENTS as its
// stream's, and the endpoint ends it.
function fixtureStreams({type, sub, stream, subject}) {
  if (type !== "subscribe") return []
  return [
    {v: 1, type: "subscribed", sub},
    ...EVENTS.map(({id, data}) => ({v: 1, type: "event", sub, stream, subject, id, data})),
    {v: 1, type: "ended", sub}
  ]
}

// EVENTS as the handler of a subscription to `stream` hears them.
const eventsOf = (stream) => EVENTS.map((event) => ({...event, event: stream}))

// The same, as a canvas hears them: each with its change's revision and
// time, null for a payload that carries neither.
const canvasEventsOf = (stream) => eventsOf(stream).map((event) => ({...event, revision: null, at: null}))

const subscribes = (sent) => sent().filter((message) => message.type === "subscribe")

describe("data goes to the endpoint under the handshake's credential", () => {
  test("invoke and action post the fixture's bodies with the bearer", async () => {
    const {api, handshake, server} = await frameClient()
    handshake()

    const [invoke, action] = fixture.requests.map((vector) => vector.body)

    assert.deepEqual(await api.invoke(invoke.ref, invoke.function, invoke.args), {temperature: 21})
    assert.deepEqual(await api.action(action.operation, action.args), {executions: []})

    assert.equal(server.requests.length, 2)

    for (const [i, request] of server.requests.entries()) {
      const vector = fixture.requests[i]
      assert.equal(request.method, "POST")
      assert.equal(request.url, fixture.routes[vector.kind])
      assert.equal(request.headers.authorization, vector.headers.authorization)
      assert.deepEqual(request.body, vector.body)
      // The credential is a header, never in the URL or the body.
      assert.ok(!request.url.includes(CREDENTIAL_VALUE))
      assert.ok(!JSON.stringify(request.body).includes(CREDENTIAL_VALUE))
    }
  })

  test("a call made before the handshake waits for it", async () => {
    const {api, handshake, server} = await frameClient()
    const pending = api.action("execution.list", {limit: 5})

    await new Promise((resolve) => setTimeout(resolve, 20))
    assert.equal(server.requests.length, 0)

    handshake()
    assert.deepEqual(await pending, {executions: []})
  })

  test("a refusal rejects with its class, sentence and stage", async () => {
    const {api, handshake} = await frameClient({answer: () => ({status: 403, body: fixture.refusal.body})})
    handshake()

    await assert.rejects(api.action("execution.list", {}), (error) => {
      assert.ok(error instanceof CyfrError)
      assert.equal(error.code, "forbidden")
      assert.equal(error.message, "This tincture does not declare that action.")
      assert.equal(error.stage, "admission")
      return true
    })
  })

  test("a qualified function's call is posted with its name as written", async () => {
    const {api, handshake, server} = await frameClient({answer: () => ({body: {v: 1, ok: true, result: {ok: "hi"}}})})
    handshake()

    const fn = "model:chat/chat@1.0.0#chat"
    assert.ok(fixture.function_names.valid.includes(fn))
    assert.deepEqual(await api.invoke("r:local.openai:2.0.0", fn, {request: {messages: []}}), {ok: "hi"})
    assert.deepEqual(server.requests[0].body, {v: 1, ref: "r:local.openai:2.0.0", function: fn, args: {request: {messages: []}}})
  })

  // json_form.json's integer case: the spelling -0 reads as 0. A page's -0
  // is written 0 (JSON.stringify), so it arrives as the case's `out`.
  test("a page's -0 is sent as 0", async () => {
    const sent = []
    const fetchFn = (url, options) => {
      sent.push(options.body)
      return fetch(url, options)
    }
    const {api, handshake} = await frameClient({fetchFn})
    handshake()

    const s32 = jsonForm.types.find(({wit}) => wit === "s32")
    const {text, out} = s32.accept.find((entry) => entry.text === "-0")
    assert.ok(Object.is(JSON.parse(text), -0))

    await api.invoke("r:local.weather:1.0.0", "api#forecast", {n: JSON.parse(text), xs: [-0]})
    assert.equal(sent.length, 1)
    assert.ok(sent[0].endsWith(`"args":{"n":${JSON.stringify(out)},"xs":[0]}}`), sent[0])
  })

  // json_form.json's f64 case: 2^53 + 1 reads as 2^53, the nearest double.
  // A page reads any integer past 2^53 in a result the same way.
  test("a result past 2^53 reads as the nearest double", async () => {
    const {api, handshake} = await frameClient({
      answer: () => ({body: '{"v":1,"ok":true,"result":{"count":9007199254740993}}'})
    })
    handshake()

    const f64 = jsonForm.types.find(({wit}) => wit === "f64")
    const {value} = f64.accept.find((entry) => entry.value === 2 ** 53)
    assert.deepEqual(await api.invoke("r:local.weather:1.0.0", "api#forecast"), {count: value})
  })

  test("an answer that does not read is refused as such", async () => {
    const {api, handshake} = await frameClient({answer: () => ({body: "not json"})})
    handshake()
    await assert.rejects(api.invoke("r:local.weather:1.0.0", "api#forecast"), {code: "invalid_answer"})
  })

  test("arguments that are not the wire's are refused before anything is sent", async () => {
    const {api, handshake, server, sockets} = await frameClient()
    handshake()

    await assert.rejects(api.invoke("", "api#forecast"), {code: "invalid_argument"})
    await assert.rejects(api.invoke("r:local.weather", "api#forecast", [1]), {code: "invalid_argument"})
    // Only a reagent's reference, its kind's one letter first, is invoked:
    // never a tincture's, a long form or a kind that is gone.
    for (const ref of ["c:local.weather:1.0.0", "reagent:local.weather:1.0.0", "t:local.weather", "local.weather"]) {
      await assert.rejects(api.invoke(ref, "api#forecast"), {code: "invalid_argument", message: "ref must be a reagent's reference"}, ref)
    }
    // A function by its canonical name, never an old operation's spelling.
    for (const fn of ["", "api#read_text", "#forecast", null]) {
      await assert.rejects(
        api.invoke("r:local.weather", fn),
        {code: "invalid_argument", message: "function must be a function's canonical name"},
        String(fn)
      )
    }
    await assert.rejects(api.stream("executions.deltas", 7, () => {}), {code: "invalid_argument"})
    await assert.rejects(api.stream("executions.deltas", null), {code: "invalid_argument"})
    for (const options of [null, [], () => {}, {onEvent: "f"}, {onEvent: {}}]) {
      await assert.rejects(api.invoke("r:local.weather:1.0.0", "api#forecast", {}, options), {code: "invalid_argument"})
    }
    assert.equal(server.requests.length, 0)
    assert.equal(sockets.length, 0)
  })
})

describe("an invoke hears its run as it happens", () => {
  const [invoke] = fixture.requests.map((vector) => vector.body)
  const [resulting, refused] = fixture.streams

  test("onEvent is called with each event of the stream in order, and the call resolves to its result", async () => {
    const {api, handshake} = await frameClient({answer: () => ({body: resulting.body})})
    handshake()

    const heard = []
    const result = await api.invoke(invoke.ref, invoke.function, invoke.args, {onEvent: (event) => heard.push(event)})
    assert.deepEqual(result, resulting.answer.result)
    assert.deepEqual(heard, resulting.events)
  })

  test("a stream that ends in a refusal rejects with it, its events heard first", async () => {
    const {api, handshake} = await frameClient({answer: () => ({body: refused.body})})
    handshake()

    const heard = []
    const {class: code, message, stage} = refused.answer.error
    await assert.rejects(api.invoke(invoke.ref, invoke.function, invoke.args, {onEvent: (event) => heard.push(event)}), {
      name: "CyfrError",
      code,
      message,
      stage
    })
    assert.deepEqual(heard, refused.events)
  })

  test("each event is heard as its line arrives, before the answer", async () => {
    const encoder = new TextEncoder()
    let endpoint
    const body = new ReadableStream({start: (controller) => (endpoint = controller)})
    const {api, handshake} = await frameClient({fetchFn: async () => new Response(body)})
    handshake()

    const lines = resulting.body.split("\n").filter((line) => line !== "")
    const heard = []
    let settled = false
    const call = api.invoke(invoke.ref, invoke.function, invoke.args, {onEvent: (event) => heard.push(event)})
    call.then(() => (settled = true))

    for (const line of lines.slice(0, -1)) endpoint.enqueue(encoder.encode(line + "\n"))
    await eventually(() => heard.length === resulting.events.length)
    assert.equal(settled, false)

    endpoint.enqueue(encoder.encode(lines.at(-1) + "\n"))
    endpoint.close()
    assert.deepEqual(await call, resulting.answer.result)
    assert.deepEqual(heard, resulting.events)
  })

  test("a handler that fails ends nothing", async () => {
    const {api, handshake} = await frameClient({answer: () => ({body: resulting.body})})
    handshake()

    let calls = 0
    const onEvent = () => {
      calls += 1
      throw new Error("the page's own")
    }
    assert.deepEqual(await api.invoke(invoke.ref, invoke.function, invoke.args, {onEvent}), resulting.answer.result)
    assert.equal(calls, resulting.events.length)
  })

  test("a one-object answer resolves as before and calls onEvent never", async () => {
    const {api, handshake} = await frameClient()
    handshake()

    const heard = []
    assert.deepEqual(await api.invoke(invoke.ref, invoke.function, invoke.args, {onEvent: (event) => heard.push(event)}), {temperature: 21})
    assert.deepEqual(heard, [])
  })
})

// A page in Aqua's browser is a public page answered one object: its run's
// events are pushed to its window as page events, each naming its invoke's
// token (`tests/fixtures/browser_frames.json`'s `page_event`).
describe("a page in Aqua's browser hears its run's events pushed to it", () => {
  const {type, detail} = frames.page_event
  const {body: posted} = fixture.public_request

  // A page at the public request's tincture whose fetches wait for the test
  // to answer them: each held with its body.
  async function pageClient() {
    const held = []
    const fetchFn = (_url, init) =>
      new Promise((resolve) => held.push({body: JSON.parse(init.body), answer: (body) => resolve(new Response(JSON.stringify(body)))}))
    const client = await frameClient({framed: false, pathname: "/t/@alice/local/weather-lookup/", fetchFn})
    const push = (ev, event) => client.onPageEvent({type, detail: JSON.stringify({ev, event})})
    return {...client, held, push}
  }

  test("two invokes at once in one document each hear only their own run's events", async () => {
    assert.equal(PAGE_EVENT, type)
    const {api, held, push, onPageEvent} = await pageClient()
    const first = []
    const second = []
    const one = api.invoke(posted.ref, posted.function, posted.args, {onEvent: (event) => first.push(event)})
    const two = api.invoke(posted.ref, posted.function, posted.args, {onEvent: (event) => second.push(event)})
    await eventually(() => held.length === 2)

    // Each carries a token of its own, as the public request does.
    const [a, b] = held.map(({body}) => body.ev)
    assert.match(a, /^[0-9a-f]{32}$/)
    assert.notEqual(a, b)
    for (const {body} of held) assert.deepEqual(body, {...posted, ev: body.ev})

    // The vector's page event, for the second: the second hears its event.
    onPageEvent({type, detail: JSON.stringify({...detail, ev: b})})
    assert.deepEqual(second, [detail.event])
    assert.deepEqual(first, [])

    push(a, {sequence: "1"})
    push(b, {sequence: "2"})
    push(a, {sequence: "3"})
    assert.deepEqual(first, [{sequence: "1"}, {sequence: "3"}])
    assert.deepEqual(second, [detail.event, {sequence: "2"}])

    // A token no invoke holds, and a detail that is no page event's, are
    // heard by none.
    push("c".repeat(32), {sequence: "4"})
    for (const bad of [undefined, "not json", JSON.stringify({ev: a}), JSON.stringify({ev: a, event: [1]}), JSON.stringify({ev: a, event: {}, x: 1})]) {
      onPageEvent({type, detail: bad})
    }
    onPageEvent(null)
    assert.equal(first.length, 2)
    assert.equal(second.length, 2)

    // A settled invoke hears nothing more; the other still does.
    held[0].answer(fixture.answers[0].body)
    assert.deepEqual(await one, fixture.answers[0].body.result)
    push(a, {sequence: "5"})
    push(b, {sequence: "6"})
    assert.deepEqual(first, [{sequence: "1"}, {sequence: "3"}])
    assert.deepEqual(second, [detail.event, {sequence: "2"}, {sequence: "6"}])

    held[1].answer(fixture.refusal.body)
    await assert.rejects(two, {code: fixture.refusal.body.error.class})
    push(b, {sequence: "7"})
    assert.equal(second.length, 3)
  })

  test("an invoke without onEvent carries no token, and a handler that fails ends nothing", async () => {
    const {api, held, push} = await pageClient()
    const plain = api.invoke(posted.ref, posted.function, posted.args)
    let calls = 0
    const failing = api.invoke(posted.ref, posted.function, posted.args, {
      onEvent: () => {
        calls += 1
        throw new Error("the page's own")
      }
    })
    await eventually(() => held.length === 2)
    assert.equal("ev" in held[0].body, false)

    push(held[1].body.ev, {sequence: "1"})
    push(held[1].body.ev, {sequence: "2"})
    assert.equal(calls, 2)
    for (const {answer} of held) answer(fixture.answers[0].body)
    assert.deepEqual(await plain, fixture.answers[0].body.result)
    assert.deepEqual(await failing, fixture.answers[0].body.result)
  })
})

describe("only the shell that created the frame hands it a port and a credential", () => {
  test("a top-level private page has no credential", async () => {
    const {api, server, sockets} = await frameClient({framed: false, pathname: PRIVATE_PATH})
    assert.equal(api.public, null)
    await assert.rejects(api.invoke("r:local.weather:1.0.0", "api#forecast"), {code: "no_frame"})
    await assert.rejects(api.stream("executions.deltas", null, () => {}), {code: "no_frame"})
    assert.equal(server.requests.length, 0)
    assert.equal(sockets.length, 0)
  })

  test("a handshake from another window is ignored", async () => {
    const {api, handshake, server} = await frameClient({handshakeTimeoutMs: 50})
    handshake({source: {name: "another window"}})

    await assert.rejects(api.invoke("r:local.weather:1.0.0", "api#forecast"), {code: "no_frame"})
    assert.equal(api.frame, null)
    assert.equal(server.requests.length, 0)
  })

  test("a credential posted to the window rather than the port is ignored", async () => {
    const {api, onWindowMessage, win, server} = await frameClient({handshakeTimeoutMs: 50})
    onWindowMessage({
      source: win.parent,
      data: {v: 1, type: CREDENTIAL, frame: FRAME, credential: CREDENTIAL_VALUE},
      ports: []
    })

    await assert.rejects(api.action("execution.list", {}), {code: "no_frame"})
    assert.equal(server.requests.length, 0)
  })

  test("a second handshake changes nothing", async () => {
    const {api, handshake, server} = await frameClient()
    handshake()
    await api.action("execution.list", {})

    handshake({frame: "frm_someone_else", credential: "frm.v1.another"})
    await api.action("execution.list", {})

    assert.equal(api.frame, FRAME)
    assert.deepEqual(
      server.requests.map((request) => request.headers.authorization),
      [`Bearer ${CREDENTIAL_VALUE}`, `Bearer ${CREDENTIAL_VALUE}`]
    )
  })

  test("a credential for another frame, on the port, is ignored", async () => {
    const {api, onWindowMessage, win} = await frameClient({handshakeTimeoutMs: 50})
    const channel = new MessageChannel()
    cleanups.push(() => channel.port1.close())
    onWindowMessage({source: win.parent, data: {v: 1, type: HANDSHAKE, frame: FRAME}, ports: [channel.port2]})
    channel.port1.postMessage({v: 1, type: CREDENTIAL, frame: "frm_someone_else", credential: "x"})

    await assert.rejects(api.action("execution.list", {}), {code: "no_frame"})
  })
})

describe("the shell replaces the credential over the port", () => {
  const RENEWED = "frm.v2.cmVuZXdlZC1mcmFtZS1jcmVkZW50aWFs"
  const renewal = (credential = RENEWED, frame = FRAME) => ({v: 1, type: CREDENTIAL, frame, credential})

  // Everything posted on the shell's end of the port before this has been
  // read once it resolves: a port delivers in order, and a closed prompt
  // is the next thing the SDK answers.
  async function settled(api, shell) {
    const closed = api.credential("sync")
    shell.postMessage(credentialClosed(FRAME, false))
    await closed
  }

  const authorizations = (server) => server.requests.map((request) => credentialOf(request.headers.authorization))

  test("a later request is made under the replacement", async () => {
    const {api, handshake, server} = await frameClient()
    const shell = handshake()
    const [invoke] = fixture.requests.map((vector) => vector.body)

    await api.invoke(invoke.ref, invoke.function, invoke.args)
    shell.postMessage(renewal())
    await settled(api, shell)
    await api.invoke(invoke.ref, invoke.function, invoke.args)

    assert.deepEqual(authorizations(server), [CREDENTIAL_VALUE, RENEWED])
    assert.equal(server.requests[1].headers.authorization, `Bearer ${RENEWED}`)
  })

  test("one for another frame, or not on the port, is ignored; the same one addressed rightly is taken", async () => {
    const {api, handshake, onWindowMessage, server, win} = await frameClient()
    const shell = handshake()
    const [invoke] = fixture.requests.map((vector) => vector.body)

    shell.postMessage(renewal("frm.v2.another-frames", "frm_someone_else"))
    shell.postMessage(renewal(""))
    shell.postMessage({...renewal(), v: 2})
    onWindowMessage({source: win.parent, data: renewal("frm.v2.from-the-window"), ports: []})
    await settled(api, shell)
    await api.invoke(invoke.ref, invoke.function, invoke.args)

    // The positive control: the same message, on the port, for this frame.
    shell.postMessage(renewal("frm.v2.another-frames"))
    await settled(api, shell)
    await api.invoke(invoke.ref, invoke.function, invoke.args)

    assert.deepEqual(authorizations(server), [CREDENTIAL_VALUE, "frm.v2.another-frames"])
  })

  test("a request or a subscription already sent keeps the credential it was sent with; the next takes the newest", async () => {
    const posted = []
    const fetchFn = (url, options) => {
      posted.push(credentialOf(options.headers.authorization))
      return fetch(url, options)
    }
    const {api, handshake, server, sent} = await frameClient({fetchFn})
    const shell = handshake()
    const [invoke] = fixture.requests.map((vector) => vector.body)

    const events = []
    const opened = api.stream("executions.deltas", SUBJECT, (event) => events.push(event))
    const inFlight = api.invoke(invoke.ref, invoke.function, invoke.args)
    await eventually(() => posted.length === 1 && subscribes(sent).length === 1)

    shell.postMessage(renewal())
    await settled(api, shell)

    assert.deepEqual(await inFlight, {temperature: 21})
    await (await opened).closed
    assert.deepEqual(events, eventsOf("executions.deltas"))

    await api.invoke(invoke.ref, invoke.function, invoke.args)
    await (await api.stream("runs.changes", null, () => {})).closed
    assert.deepEqual(posted, [CREDENTIAL_VALUE, RENEWED])
    assert.deepEqual(authorizations(server), [CREDENTIAL_VALUE, RENEWED])
    assert.deepEqual(
      subscribes(sent).map((message) => message.credential),
      [CREDENTIAL_VALUE, RENEWED]
    )
  })

  test("a subscription waiting for its connection to open is sent under the credential the shell handed last", async () => {
    const {api, handshake, sockets} = await frameClient({opens: false})
    const shell = handshake()
    const opened = api.stream("runs.changes", null, () => {})
    await eventually(() => sockets.length === 1)

    shell.postMessage(renewal())
    await settled(api, shell)
    sockets[0].open()
    await (await opened).closed
    assert.deepEqual(
      sockets[0].sent.map((message) => message.credential),
      [RENEWED]
    )
  })
})

// A key press as the browser makes one, Ctrl and Alt held unless `held` says otherwise.
const keyPress = (key, held = {}) => ({
  key,
  isTrusted: true,
  ctrlKey: true,
  altKey: true,
  metaKey: false,
  shiftKey: false,
  ...held,
  prevented: false,
  preventDefault() {
    this.prevented = true
  }
})

describe("shell verbs go over the port", () => {
  // A canvas's own verbs (`CANVAS_VERBS`) are its page's alone (below).
  test("each verb is the wire's message for this frame", async () => {
    const {api, handshake, onKeydown} = await frameClient()
    const shell = handshake()
    await eventually(() => api.frame === FRAME)

    for (const {verb, message} of fixture.shell.filter(({verb}) => !CANVAS_VERBS.includes(verb))) {
      const received = nextMessage(shell)
      let asking = null
      // `key` is no call: the person's own key press sends it.
      if (verb === "key") onKeydown(keyPress(message.args.direction === "previous" ? "ArrowLeft" : "ArrowRight"))
      else if (verb === "open" && "card" in message.args) {
        asking = api.openLink(message.args.card, message.args.revision, message.args.url)
      } else if (verb === "open") asking = api.open(message.args.ref, message.args.subject ?? null)
      else if (verb === "title") api.title(message.args.title)
      else if (verb === "credential") api.credential(message.args.name)
      else if (verb === "request") asking = api.request(message.args.operation, message.args.args)
      else api[verb]()
      const got = await received
      // An open and a request are numbered by the page's own count, each
      // answer under it.
      const call = verb === "request" || verb === "open" ? got.args.call : undefined
      assert.deepEqual(got, call === undefined ? message : {...message, args: {...message.args, call}}, verb)
      if (verb === "open") {
        shell.postMessage(toFrameMessage("opened", FRAME, {call, outcome: "opened"}))
        assert.deepEqual({...(await asking)}, {outcome: "opened"})
      } else if (asking) {
        shell.postMessage(toFrameMessage("decided", FRAME, {call, outcome: "approved"}))
        assert.deepEqual({...(await asking)}, {outcome: "approved"})
      }
    }
  })

  test("a link is answered with its place in the text, so a page draws what the SDK found and searches nothing", async () => {
    const {api} = await frameClient()
    for (const [text, urls] of [
      // An address found again inside a longer one before it, and one inside a word before it.
      ["see https://example.org/a and https://example.org", ["https://example.org/a", "https://example.org"]],
      ["xhttps://example.org then https://example.org", ["https://example.org"]],
      // A repeated address at each place, punctuation and a wide character before it.
      ['(https://a.example), é "https://a.example" https://a.example.', ["https://a.example", "https://a.example", "https://a.example"]]
    ]) {
      const found = api.links(text)
      assert.deepEqual(
        found.map(({url}) => url),
        urls,
        text
      )
      let end = 0
      for (const link of found) {
        assert.deepEqual(Object.keys(link), ["url", "start", "end"], text)
        assert.equal(text.slice(link.start, link.end), link.url, text)
        assert.ok(link.start >= end, text)
        end = link.end
      }
    }
    assert.deepEqual(api.links("see https://example.org/a and https://example.org"), [
      {url: "https://example.org/a", start: 4, end: 25},
      {url: "https://example.org", start: 30, end: 49}
    ])
    for (const {text, links} of proseLinks.texts) {
      assert.deepEqual(api.links(text), links, text)
    }
  })

  test("a card's link is found in its text and opened by the card, its revision and the link", async () => {
    const {api, handshake} = await frameClient()
    const shell = handshake()
    await eventually(() => api.frame === FRAME)

    const text = "Book it (https://example.com/plan?week=12), not javascript:alert(1) or https://a@b.example."
    assert.deepEqual(api.links(text), [{url: "https://example.com/plan?week=12", start: 9, end: 41}])
    assert.deepEqual(api.links(42), [])

    const received = nextMessage(shell)
    const opening = api.openLink("msg_1", 7, "https://example.com/plan?week=12")
    const got = await received
    assert.deepEqual(got, {
      v: 1,
      verb: "open",
      frame: FRAME,
      args: {card: "msg_1", revision: 7, url: "https://example.com/plan?week=12", call: got.args.call}
    })
    shell.postMessage(toFrameMessage("opened", FRAME, {call: got.args.call, outcome: "refused", reason: "not_found"}))
    assert.deepEqual({...(await opening)}, {outcome: "refused", reason: "not_found"})

    // A link with no card, no revision or no address is refused before anything is sent.
    for (const [card, revision, url] of [[null, 7, "https://x.example"], ["msg_1", -1, "https://x.example"], ["msg_1", 7, ""]]) {
      await assert.rejects(api.openLink(card, revision, url), (error) => error.code === "invalid_argument")
    }
  })

  test("the person's Ctrl+Alt with the left or the right arrow is sent as key, and no other key press is", async () => {
    const {api, handshake, onKeydown} = await frameClient()
    // Before the shell says which the page is, nothing is sent.
    const early = keyPress("ArrowLeft")
    onKeydown(early)
    const shell = handshake()
    const heard = []
    shell.onmessage = (event) => heard.push(event.data)
    // The page's kind is known once its first verb has gone.
    api.ready()
    await eventually(() => heard.length === 1)

    for (const held of [{ctrlKey: false}, {altKey: false}, {shiftKey: true}, {metaKey: true}, {isTrusted: false}]) {
      onKeydown(keyPress("ArrowRight", held))
    }
    onKeydown(keyPress("ArrowUp"))
    const right = keyPress("ArrowRight")
    const left = keyPress("ArrowLeft")
    onKeydown(right)
    onKeydown(left)

    const keys = () => heard.filter((message) => message.verb === "key")
    await eventually(() => keys().length >= 2)
    await new Promise((resolve) => setTimeout(resolve, 20)) // sleep-ok: room for a stray message to arrive
    assert.deepEqual(keys(), [
      {v: 1, verb: "key", frame: FRAME, args: {direction: "next"}},
      {v: 1, verb: "key", frame: FRAME, args: {direction: "previous"}}
    ])
    assert.deepEqual([early.prevented, right.prevented, left.prevented], [false, true, true])
  })

  test("a page that is no canvas sends no failure", async () => {
    const {api, handshake, onPageError} = await frameClient()
    const shell = handshake()
    const received = []
    shell.onmessage = (event) => received.push(event.data)

    onPageError({message: "the page's own bug"})
    // The positive control: a verb after it arrives, alone.
    api.ready()

    await eventually(() => received.length === 1)
    await new Promise((resolve) => setTimeout(resolve, 20))
    assert.deepEqual(received, [{v: 1, verb: "ready", frame: FRAME, args: {}}])
  })

  test("there is no verb that raises the frame", async () => {
    const {api} = await frameClient()
    assert.equal(api.focus, undefined)
  })
})

describe("a credential is asked for through the shell's prompt", () => {
  test("the prompt's close resolves with whether an entry was saved, and nothing else", async () => {
    const {api, handshake} = await frameClient()
    const shell = handshake()
    await eventually(() => api.frame === FRAME)

    const asked = nextMessage(shell)
    const answer = api.credential("weather-api")
    assert.deepEqual(await asked, fixture.shell.find((vector) => vector.verb === "credential").message)

    // Another frame's close, a close carrying more, and an unknown type are ignored.
    shell.postMessage(credentialClosed("frm_someone_else", true))
    shell.postMessage({...credentialClosed(FRAME, true), value: "s3cret"})
    shell.postMessage({v: 1, type: "cyfr:credential-value", frame: FRAME, value: "s3cret"})
    shell.postMessage(credentialClosed(FRAME, false))

    assert.deepEqual(await answer, {saved: false})

    // The next ask is its own.
    const again = api.credential("weather-api")
    shell.postMessage(credentialClosed(FRAME, true))
    assert.deepEqual(await again, {saved: true})
  })

  test("one prompt at a time, a name is required, and a page that is no frame has no shell", async () => {
    const {api, handshake} = await frameClient()
    handshake()
    const first = api.credential("one")
    await assert.rejects(api.credential("two"), {code: "pending"})
    await assert.rejects(api.credential(""), {code: "invalid_argument"})
    assert.ok(first instanceof Promise)

    const outside = await frameClient({framed: false})
    await assert.rejects(outside.api.credential("one"), {code: "no_frame"})
  })

  test("verbs called before the handshake are sent once the port arrives", async () => {
    const {api, handshake} = await frameClient()
    api.ready()
    api.title("Lisbon")

    const shell = handshake()
    const received = []
    shell.onmessage = (event) => received.push(event.data)

    await eventually(() => received.length === 2)
    assert.deepEqual(
      received.map((message) => message.verb),
      ["ready", "title"]
    )
    assert.ok(received.every((message) => message.frame === FRAME))
  })

  test("outside a frame a verb does nothing", async () => {
    const {api} = await frameClient({framed: false})
    assert.equal(api.ready(), undefined)
  })
})

describe("a stream is delivered over the frame's stream connection", () => {
  async function opened(options) {
    const client = await frameClient(options)
    client.handshake()
    return client
  }

  test("each event reaches onEvent, and the stream ends with the endpoint's", async () => {
    const {api, sockets} = await opened()
    const events = []
    const handle = await api.stream("executions.deltas", SUBJECT, (event) => events.push(event))

    await handle.closed
    assert.deepEqual(events, eventsOf("executions.deltas"))
    assert.equal(sockets.length, 1)
  })

  test("what the frame sends is the fixture's: a subscribe per stream, numbered from 1, and an unsubscribe", async () => {
    const [first, second] = CONNECTION.from_frame
    const {api, sockets, sent} = await opened({streams: () => []})

    api.stream(first.stream, first.subject, () => {})
    const later = api.stream(second.stream, second.subject, () => {})
    await eventually(() => sent().length === 2)
    sockets[0].say({v: 1, type: "subscribed", sub: second.sub})
    ;(await later).close()

    assert.deepEqual(sent(), CONNECTION.from_frame)
    assert.equal(sockets.length, 1)
  })

  test("the endpoint's answers, in the fixture's order, are heard as the fixture's events", async () => {
    const {api, sockets, sent} = await opened({streams: () => []})
    const reads = CONNECTION.heard.map(({sub}) => {
      const {stream, subject} = CONNECTION.from_frame.find((message) => message.sub === sub)
      const read = {sub, events: [], ended: false}
      read.opened = api.stream(stream, subject, (event) => read.events.push(event))
      return read
    })
    await eventually(() => sent().length === reads.length)
    assert.deepEqual(
      sent().map((message) => message.sub),
      reads.map(({sub}) => sub)
    )

    for (const message of CONNECTION.to_frame) sockets[0].say(message)
    for (const read of reads) {
      await (await read.opened).closed
      read.ended = true
    }

    assert.deepEqual(
      reads.map(({sub, events, ended}) => ({sub, events, ended})),
      CONNECTION.heard
    )
    assert.equal(sockets.length, 1)
  })

  test("a handler that throws does not end the stream", async () => {
    const {api} = await opened()
    const seen = []
    const handle = await api.stream("executions.deltas", null, (event) => {
      seen.push(event.id)
      throw new Error("the page's own bug")
    })

    await handle.closed
    assert.deepEqual(seen, [1, 2])
  })

  test("closed before its subscribe is sent, it sends nothing and rejects cancelled", async () => {
    const cancelled = {code: "cancelled", message: "The stream was closed before it opened."}

    // Before the shell handed the frame its credential.
    const early = await frameClient()
    const waiting = early.api.stream("runs.changes", null, () => {})
    waiting.close()
    await assert.rejects(waiting, cancelled)
    early.handshake()
    await tick()
    assert.equal(early.sockets.length, 0)

    // While the connection opens.
    const {api, sockets} = await opened({opens: false})
    const opening = api.stream("runs.changes", null, () => {})
    await eventually(() => sockets.length === 1)
    opening.close()
    await assert.rejects(opening, cancelled)
    sockets[0].open()
    await tick()
    assert.deepEqual(sockets[0].sent, [])
  })

  test("closed while it waits for its answer, it sends unsubscribe and rejects cancelled; the answer moves nothing", async () => {
    const {api, sockets, sent} = await opened({streams: () => []})
    const events = []
    const pending = api.stream("runs.changes", null, (event) => events.push(event))
    await eventually(() => sent().length === 1)

    pending.close()
    await assert.rejects(pending, {code: "cancelled"})
    pending.close()
    sockets[0].say({v: 1, type: "subscribed", sub: 1})
    sockets[0].say({v: 1, type: "event", sub: 1, stream: "runs.changes", subject: null, id: null, data: {kind: "failed"}})
    await tick()

    assert.deepEqual(sent(), [
      {...CONNECTION.from_frame[1], sub: 1},
      {...CONNECTION.from_frame[2], sub: 1}
    ])
    assert.deepEqual(events, [])
  })

  test("closed when open, it sends unsubscribe, its closed resolves and nothing more is delivered; the promise's close is the handle's", async () => {
    const {api, sockets, sent} = await opened({streams: ({type, sub}) => (type === "subscribe" ? [{v: 1, type: "subscribed", sub}] : [])})
    const events = []
    const pending = api.stream("runs.changes", null, (event) => events.push(event))
    const handle = await pending
    const event = (id) => ({v: 1, type: "event", sub: 1, stream: "runs.changes", subject: null, id, data: {kind: "failed"}})

    sockets[0].say(event(1))
    handle.close()
    await handle.closed
    sockets[0].say(event(2))
    pending.close()
    handle.close()
    await tick()

    assert.deepEqual(events, [{id: 1, event: "runs.changes", data: {kind: "failed"}}])
    assert.deepEqual(
      sent().map(({type, sub}) => [type, sub]),
      [
        ["subscribe", 1],
        ["unsubscribe", 1]
      ]
    )
  })

  test("a closed connection ends every subscription it carried, and the next stream opens a new one", async () => {
    const {api, sockets, sent} = await opened({
      streams: ({type, sub, stream}) => (type === "subscribe" && stream === "runs.changes" ? [{v: 1, type: "subscribed", sub}] : [])
    })
    const open = await api.stream("runs.changes", null, () => {})
    const pending = api.stream("executions.deltas", SUBJECT, () => {})
    await eventually(() => sent().length === 2)

    sockets[0].drop()
    const unreachable = {code: "unavailable", message: "The endpoint could not be reached."}
    await assert.rejects(open.closed, unreachable)
    await assert.rejects(pending, unreachable)

    const again = await api.stream("runs.changes", null, () => {})
    assert.equal(sockets.length, 2)
    assert.deepEqual(
      sockets.map((socket) => socket.sent.map(({sub}) => sub)),
      [[1, 2], [3]]
    )
    again.close()
  })

  test("a refusal rejects the open with its class, and delivers nothing", async () => {
    const {error} = fixture.refusal.body
    const {api} = await opened({streams: ({sub}) => [{v: 1, type: "ended", sub, error}]})
    const events = []

    await assert.rejects(api.stream("executions.deltas", null, (event) => events.push(event)), {
      code: "forbidden",
      message: error.message,
      stage: "admission"
    })
    assert.deepEqual(events, [])
  })

  // tests/fixtures/tincture_wire.json's stream_rejections: each answer a
  // subscription can get that opens no stream, and how the SDK rejects it.
  // No answer is the connection that never opened, that the SDK could not
  // open, or that closed after the subscribe went.
  test("a subscription that got no answer rejects unavailable with no stage; any other, as its refusal", async () => {
    const {cases} = fixture.stream_rejections
    assert.ok(cases.some(({answer}) => answer === null))
    assert.ok(cases.some(({answer}) => answer?.error && fixture.stream_rejections.no_answer_classes.includes(answer.error.class)))
    assert.ok(cases.some(({rejects}) => rejects.stage === "admission"))

    const unanswered = {
      "the connection never opens": async () => {
        const client = await opened({opens: false})
        const pending = client.api.stream("executions.deltas", null, () => {})
        await eventually(() => client.sockets.length === 1)
        client.sockets[0].drop()
        return pending
      },
      "the connection cannot be made": async () => {
        const client = await opened({
          socketFn: () => {
            throw new SyntaxError("The URL's scheme must be either 'ws' or 'wss'.")
          }
        })
        return client.api.stream("executions.deltas", null, () => {})
      },
      "the connection closes after the subscribe": async () => {
        const drop = (_message, socket) => {
          setTimeout(() => socket.drop(), 0)
          return []
        }
        return (await opened({streams: drop})).api.stream("executions.deltas", null, () => {})
      }
    }

    for (const {answer, rejects} of cases) {
      // The fixture's answer names the first subscription a frame makes.
      const answered = async () => (await opened({streams: () => [answer]})).api.stream("executions.deltas", null, () => {})
      const ways = answer === null ? Object.entries(unanswered) : [[JSON.stringify(answer), answered]]
      for (const [way, open] of ways) {
        await assert.rejects(open(), (error) => {
          assert.ok(error instanceof CyfrError, way)
          const read = {class: error.code, message: error.message}
          if ("stage" in error) read.stage = error.stage
          assert.deepEqual(read, rejects, way)
          return true
        })
      }
    }
  })

  test("a message that does not read, names no live subscription, or comes before it opened, moves nothing", async () => {
    const {api} = await opened({
      streams: ({type, sub, stream, subject}) =>
        type !== "subscribe"
          ? []
          : [
              "not json",
              {v: 1, type: "ended", sub, error: {class: "forbidden", message: "no"}},
              {v: 1, type: "subscribed", sub: sub + 1},
              {v: 1, type: "subscribed", sub, origin: "elsewhere"},
              {v: 2, type: "subscribed", sub},
              {v: 1, type: "event", sub, stream, subject, id: 0, data: {early: true}},
              {v: 1, type: "subscribed", sub},
              {v: 1, type: "event", sub, stream, subject, id: "1", data: {}},
              {v: 1, type: "ended", sub: sub + 1},
              ...fixtureStreams({type, sub, stream, subject}).slice(1)
            ]
    })
    const events = []
    await (await api.stream("executions.deltas", SUBJECT, (event) => events.push(event))).closed
    assert.deepEqual(events, eventsOf("executions.deltas"))
  })

  test("the connection is the tincture's, at the base's host, ws for http and wss for https, the credential never in it", async () => {
    const {api, sockets, server} = await opened()
    await (await api.stream("runs.changes", null, () => {})).closed
    assert.equal(sockets[0].url, new URL(CONNECTION.paths.tincture, server.base.replace(/^http:/, "ws:")).href)
    assert.equal(new URL(sockets[0].url).pathname, SOCKET_PATH)

    const endpoint = stubSockets({answer: fixtureStreams})
    const win = frameWindow()
    const {api: secure, onWindowMessage} = createClient({win, fetchFn: fetch, socketFn: endpoint.socketFn, base: "https://cyfr.test/_s/x/index.html"})
    const channel = new MessageChannel()
    cleanups.push(() => channel.port1.close())
    onWindowMessage({source: win.parent, data: {v: 1, type: HANDSHAKE, frame: FRAME}, ports: [channel.port2]})
    channel.port1.postMessage({v: 1, type: CREDENTIAL, frame: FRAME, credential: CREDENTIAL_VALUE})
    await (await secure.stream("runs.changes", null, () => {})).closed
    assert.equal(endpoint.sockets[0].url, "wss://cyfr.test/_f/v1/socket")

    for (const socket of [...sockets, ...endpoint.sockets]) assert.ok(!socket.url.includes(CREDENTIAL_VALUE))
  })
})

describe("a public tincture's top-level page names itself", () => {
  test("its requests carry public and no bearer, and it opens no stream", async () => {
    const {api, server, sockets} = await frameClient({framed: false})
    const identity = {athanor: "@home", publisher: "local", name: "weather"}
    assert.deepEqual(api.public, identity)

    const [invoke] = fixture.requests.map((vector) => vector.body)
    assert.deepEqual(await api.invoke(invoke.ref, invoke.function, invoke.args), {temperature: 21})
    await assert.rejects(api.stream("executions.deltas", null, () => {}), {code: "no_frame"})

    assert.equal(server.requests.length, 1)
    assert.equal(server.requests[0].headers.authorization, undefined)
    assert.deepEqual(server.requests[0].body, {...invoke, public: identity})
    assert.equal(sockets.length, 0)
  })

  test("an encoded path reads as its decoded one", async () => {
    const {api} = await frameClient({framed: false, pathname: "/t/%40alice/stripe.com/pay-desk/"})
    assert.deepEqual(api.public, {athanor: "@alice", publisher: "stripe.com", name: "pay-desk"})
  })

  // A page Aqua puts into its browser's window is a top-level page at the
  // reserved origin, at a public tincture's path: the client is in its
  // public mode there, as it is, with nothing changed for it.
  test("a page put into Aqua's browser is in public mode at its entry and below it", async () => {
    for (const pathname of ["/t/@home/local/plain", "/t/@home/local/plain/", "/t/@home/local/plain/sub/page.html"]) {
      const {api, server, sockets} = await frameClient({framed: false, pathname})
      const identity = {athanor: "@home", publisher: "local", name: "plain"}
      assert.deepEqual(api.public, identity, pathname)

      const [invoke] = fixture.requests.map((vector) => vector.body)
      await api.invoke(invoke.ref, invoke.function, invoke.args)
      assert.equal(server.requests[0].headers.authorization, undefined)
      assert.deepEqual(server.requests[0].body, {...invoke, public: identity})
      assert.equal(sockets.length, 0)
    }
  })

  test("a framed page waits for its shell even at a /t/ path", async () => {
    const {api, server} = await frameClient({handshakeTimeoutMs: 50})
    assert.equal(api.public, null)
    await assert.rejects(api.action("execution.list", {}), {code: "no_frame"})
    assert.equal(server.requests.length, 0)
  })
})

// ---- a canvas's page ----------------------------------------------------------

// The fixture's canvas open: its frame, credential and canvas block, as the
// shell's handshake reply carries them, and its stream connection's path.
const [{frame: CANVAS, reply: OPEN}] = fixture.canvas.handshake.valid
const [{socket_path: SOCKET}] = fixture.canvas.paths.valid.filter(({frame}) => frame === CANVAS)
const DECLARED = OPEN.canvas.streams[0]

// What the bridge tells a shown canvas after its credential: its state.
const SHOWN = [["state", {state: "live"}]]

// A canvas page's SDK. `open()` plays the bridge for a canvas: the
// handshake from the parent window, then over the port the canvas message,
// the credential and anything in `told`; `heard` is every message the page
// posts the shell.
async function canvasClient({block = OPEN.canvas, streams} = {}) {
  const client = await frameClient({streams})
  const heard = []

  const open = (told = []) => {
    const channel = new MessageChannel()
    cleanups.push(() => channel.port1.close())
    channel.port1.onmessage = (event) => heard.push(event.data)
    client.onWindowMessage({source: client.win.parent, data: {v: 1, type: HANDSHAKE, frame: CANVAS}, ports: [channel.port2]})
    channel.port1.postMessage(toFrameMessage("canvas", CANVAS, block))
    channel.port1.postMessage({v: 1, type: CREDENTIAL, frame: CANVAS, credential: OPEN.credential})
    for (const [verb, args] of told) channel.port1.postMessage(toFrameMessage(verb, CANVAS, args))
    return channel.port1
  }

  return {...client, open, heard}
}

// Everything posted on the port before this has been read once it resolves:
// a port delivers in order, and the SDK's own verbs answer in order too.
async function settled({api, heard}) {
  const count = heard.length
  api.ready()
  await eventually(() => heard.length > count)
}

// What the page heard of what the shell told it, after the port drained.
const tick = () => new Promise((resolve) => setTimeout(resolve, 20))

// The path of each connection a canvas's SDK opened.
const paths = (sockets) => sockets.map((socket) => new URL(socket.url).pathname)

describe("a canvas's streams go over its open's own connection", () => {
  test("a declared stream subscribes on the data path's connection, under the canvas's credential", async () => {
    const {api, open, server, sockets} = await canvasClient()
    open(SHOWN)

    const events = []
    const handle = await api.stream(DECLARED.name, DECLARED.subject, (event) => events.push(event))
    await handle.closed

    assert.deepEqual(events, canvasEventsOf(DECLARED.name))
    assert.equal(sockets.length, 1)
    assert.equal(sockets[0].url, new URL(SOCKET, server.base.replace(/^http:/, "ws:")).href)
    assert.deepEqual(sockets[0].sent, [
      {v: 1, type: "subscribe", sub: 1, credential: OPEN.credential, stream: DECLARED.name, subject: DECLARED.subject}
    ])
    assert.equal(server.requests.length, 0)
  })

  test("a stream asked for before the handshake goes there once the canvas is open", async () => {
    const {api, open, sockets} = await canvasClient()
    const opened = api.stream(DECLARED.name, DECLARED.subject, () => {})
    await tick()
    assert.equal(sockets.length, 0)

    open(SHOWN)
    await (await opened).closed
    assert.deepEqual(paths(sockets), [SOCKET])
  })

  test("a pair the canvas does not declare is refused before anything is sent", async () => {
    const {api, open, sockets} = await canvasClient()
    open()

    for (const [name, subject] of [
      ["executions.deltas", null],
      [DECLARED.name, "doge"],
      [DECLARED.name, null]
    ]) {
      await assert.rejects(api.stream(name, subject, () => {}), (error) => {
        assert.ok(error instanceof CyfrError)
        assert.equal(error.code, "forbidden")
        assert.equal(error.stage, "admission")
        return true
      })
    }
    assert.equal(sockets.length, 0)
  })

  test("a canvas that declares nothing opens no stream", async () => {
    const {api, open, sockets} = await canvasClient({block: {...OPEN.canvas, streams: []}})
    open()
    await assert.rejects(api.stream(DECLARED.name, DECLARED.subject, () => {}), {code: "forbidden"})
    assert.equal(sockets.length, 0)
  })

  test("a second canvas message, or one for another frame, changes nothing", async () => {
    const {api, open, sockets} = await canvasClient()
    const shell = open(SHOWN)
    shell.postMessage(toFrameMessage("canvas", CANVAS, {...OPEN.canvas, streams: [{name: "executions.deltas", subject: null}]}))
    shell.postMessage(
      toFrameMessage("canvas", "frm_00aa11bb22", {
        ...OPEN.canvas,
        mode: "live",
        data_path: "/_f/v1/o/frm_00aa11bb22/",
        streams: [{name: "executions.deltas", subject: null}]
      })
    )
    await tick()

    await assert.rejects(api.stream("executions.deltas", null, () => {}), {code: "forbidden"})
    await (await api.stream(DECLARED.name, DECLARED.subject, () => {})).closed
    assert.deepEqual(paths(sockets), [SOCKET])
    assert.deepEqual(
      sockets[0].sent.map(({stream}) => stream),
      [DECLARED.name]
    )
  })
})

// A canvas the layout holds hidden, a second canvas or one behind a full
// frame, is opened frozen: the bridge hands it its open, its credential and
// then `state` `frozen`, and its credential is suspended, so the endpoint
// answers its subscription as tests/fixtures/tincture_wire.json's
// suspended-frame stream rejection (`ended` with `forbidden`,
// `admission`, and `reason` `frame_suspended`), a refusal a page opening
// again meets again.
// The delivery contract's vectors: one canvas connection, each
// subscription answered with its messages of `delivery.to_frame`.
const DELIVERY = fixture.delivery
const PICTURED = {name: "schedules.changes", subject: null}
const deliveryOf = (sub) => DELIVERY.to_frame.filter((message) => message.sub === sub)

describe("a canvas's stream keeps the delivery contract", () => {
  test("it hears each vector's picture, changes, resync and states, and reads its state", async () => {
    const block = {...OPEN.canvas, streams: [PICTURED]}
    const {api, open, sent} = await canvasClient({
      block,
      streams: (message) => (message.type === "subscribe" ? deliveryOf(message.sub) : [])
    })
    open(SHOWN)

    const heard = new Map(DELIVERY.heard.map(({sub}) => [sub, []]))
    const handles = []
    for (const {sub} of DELIVERY.heard) {
      handles.push(await api.stream(PICTURED.name, PICTURED.subject, (event) => heard.get(sub).push(event)))
    }
    await eventually(() =>
      DELIVERY.heard.every(({sub, events, state}, index) => heard.get(sub).length === events.length && handles[index].state === state)
    )

    for (const [index, vector] of DELIVERY.heard.entries()) {
      const events = heard.get(vector.sub).map((event) => {
        if (event.event !== "unavailable") return event
        // When it opens again is the SDK's own: a time within its first wait.
        const wait = Date.parse(event.data.retry_at) - Date.now()
        assert.ok(wait > 0 && wait <= 1000, `retry_at ${event.data.retry_at} is within a second`)
        return {...event, data: {retry_at: "retry_at"}}
      })
      assert.deepEqual(events, vector.events, `subscription ${vector.sub}`)
      assert.equal(handles[index].state, vector.state, `subscription ${vector.sub}'s state`)
    }

    // Denied, the stream ended and is not asked for again; with no answer,
    // or suspended while the canvas is shown, it is, under a new number,
    // once its wait is over.
    await handles[1].closed
    const reopens = DELIVERY.heard.filter((vector) => vector.reopens).length
    const reopened = () =>
      sent().filter((message) => message.type === "subscribe" && message.sub > DELIVERY.heard.length)
    await eventually(() => reopened().length === reopens, {tries: 40, stepMs: 50})
    await tick()
    assert.equal(reopened().length, reopens)
    assert.ok(reopened().every((message) => message.stream === PICTURED.name))
    for (const handle of handles) handle.close()
    assert.deepEqual(
      handles.map((handle) => handle.state),
      ["ended", "denied", "ended", "ended"]
    )
  })

  test("a lost connection opens each stream again, its fresh picture announced as a resync", async () => {
    const block = {...OPEN.canvas, streams: [PICTURED]}
    const picture = deliveryOf(1).slice(0, 3)
    const {api, open, sockets} = await canvasClient({
      block,
      streams: (message) =>
        message.type === "subscribe" ? picture.map((reply) => ({...reply, sub: message.sub})) : []
    })
    open(SHOWN)

    const events = []
    const handle = await api.stream(PICTURED.name, PICTURED.subject, (event) => events.push(event.event))
    await eventually(() => events.length === 2)
    sockets[0].drop()

    assert.equal(handle.state, "unavailable")
    await eventually(() => events.length >= 6, {tries: 40, stepMs: 50})
    assert.deepEqual(events, [
      "schedules.changes",
      "snapshot",
      "unavailable",
      "resync",
      "schedules.changes",
      "snapshot"
    ])
    assert.equal(handle.state, "live")
    assert.equal(sockets.length, 2)
    handle.close()
  })

  // Every close the fixture does not name final, its CYFR's opening closing
  // among them, is heard as a broken connection: the stream opens again.
  const finals = fixture.connection.final_close_codes
  for (const [reason, code] of Object.entries(fixture.connection.close_codes).filter(([reason]) => !finals.includes(reason))) {
    test(`a connection the endpoint closed ${reason} (${code}) opens each stream again`, async () => {
      const block = {...OPEN.canvas, streams: [PICTURED]}
      const picture = deliveryOf(1).slice(0, 3)
      const {api, open, sockets} = await canvasClient({
        block,
        streams: (message) =>
          message.type === "subscribe" ? picture.map((reply) => ({...reply, sub: message.sub})) : []
      })
      open(SHOWN)

      const events = []
      const handle = await api.stream(PICTURED.name, PICTURED.subject, (event) => events.push(event.event))
      await eventually(() => events.length === 2)
      sockets[0].drop(code)

      assert.equal(handle.state, "unavailable")
      await eventually(() => handle.state === "live", {tries: 40, stepMs: 50})
      assert.equal(sockets.length, 2)
      handle.close()
    })
  }

  test("a connection the endpoint closed for a newer one of the same frame opens nothing again", async () => {
    const block = {...OPEN.canvas, streams: [PICTURED]}
    const {api, open, sockets} = await canvasClient({
      block,
      streams: (message) => (message.type === "subscribe" ? deliveryOf(1).slice(0, 3) : [])
    })
    open(SHOWN)

    const handle = await api.stream(PICTURED.name, PICTURED.subject, () => {})
    sockets[0].drop(fixture.connection.close_codes.replaced)
    await assert.rejects(handle.closed, {code: "unavailable"})
    assert.equal(handle.state, "ended")
    await tick()
    assert.equal(sockets.length, 1)
  })

  test("a stream opening again on a connection closed for a newer one ends too, its closed settled", async () => {
    const block = {...OPEN.canvas, streams: [PICTURED]}
    // The first connection answers the picture; the second never answers.
    const {api, open, sockets} = await canvasClient({
      block,
      streams: (message, socket) =>
        message.type === "subscribe" && socket === sockets[0] ? deliveryOf(1).slice(0, 3) : []
    })
    open(SHOWN)

    const handle = await api.stream(PICTURED.name, PICTURED.subject, () => {})
    sockets[0].drop()
    await eventually(() => sockets.length === 2 && sockets[1].sent.length === 1, {tries: 40, stepMs: 50})
    sockets[1].drop(fixture.connection.close_codes.replaced)

    // Bounded: a closed that never settles fails here rather than hanging.
    const never = new Promise((_resolve, reject) => setTimeout(() => reject(new Error("closed never settled")), 2000))
    await assert.rejects(Promise.race([handle.closed, never]), {code: "unavailable"})
    assert.equal(handle.state, "ended")
  })
})

// A canvas's stream that opened once is the page's: a pause waits and opens
// again, a refusal under a credential the shell has since replaced is asked
// again under the newest, and only a refusal under the newest that is no
// pause denies it.
describe("a canvas's stream is denied only by its frame's newest credential", () => {
  const RENEWED = "frm.v2.cmVuZXdlZC1jYW52YXMtY3JlZGVudGlhbA"
  const renewal = (credential = RENEWED) => ({v: 1, type: CREDENTIAL, frame: CANVAS, credential})
  const picture = (sub) => deliveryOf(1).slice(0, 3).map((reply) => ({...reply, sub}))
  const {pause_classes: PAUSES, cases: REJECTIONS} = fixture.stream_rejections
  const pauses = REJECTIONS.filter(({answer}) => answer?.error && PAUSES.includes(answer.error.class))
  // What the CYFR ends a stream with when the frame may no longer read it,
  // each denied today and still: the person removed, their seat in a shared
  // thread ended or the canvas drawn anew (the frame's credentials revoked,
  // Sanctum.TinctureAuth), a share withdrawn or the canvas's release moved
  // (`frame_moved`), and the stream's grant gone from the canvas.
  const DENIALS = [
    {v: 1, type: "ended", sub: 1, error: {class: "unauthenticated", message: "The presented credential has been revoked", stage: "admission"}},
    deliveryOf(2).find(({type}) => type === "ended"),
    REJECTIONS.find(({why}) => why === "a stream the tincture does not declare").answer
  ]

  // A shown canvas whose endpoint answers each subscribe with `answer(message)`.
  async function shownCanvas(answer) {
    const endpoint = {answer}
    const client = await canvasClient({
      block: {...OPEN.canvas, streams: [PICTURED]},
      streams: (message) => (message.type === "subscribe" ? endpoint.answer(message) : [])
    })
    const shell = client.open(SHOWN)
    return {...client, endpoint, shell}
  }

  for (const {why, answer: refused} of pauses) {
    test(`re-asked and refused as a pause (${why}), it waits and opens again by itself, never denied`, async () => {
      const {api, sent, sockets, endpoint} = await shownCanvas(({sub}) => picture(sub))
      const events = []
      const handle = await api.stream(PICTURED.name, PICTURED.subject, (event) => events.push(event))
      await eventually(() => events.length === 2)

      // The connection breaks; the CYFR refuses the stream's next subscribe
      // as a pause, and answers the one after.
      let refusals = 0
      endpoint.answer = ({sub}) => (refusals++ === 0 ? [{...refused, sub}] : picture(sub))
      sockets[0].drop()
      await eventually(() => refusals === 1, {tries: 40, stepMs: 50})
      await eventually(() => events.filter(({event}) => event === "unavailable").length === 2)
      assert.equal(handle.state, "unavailable")
      const wait = Date.parse(events.at(-1).data.retry_at) - Date.now()
      assert.ok(wait > 1000 && wait <= 2000, `the second wait doubles the first: ${wait} ms`)

      await eventually(() => handle.state === "live", {tries: 60, stepMs: 50})
      assert.deepEqual(
        events.map(({event}) => event),
        ["schedules.changes", "snapshot", "unavailable", "unavailable", "resync", "schedules.changes", "snapshot"]
      )
      assert.ok(!events.some(({event}) => event === "denied"))
      assert.equal(subscribes(sent).length, 3)
      handle.close()
    })
  }

  test("ended mid-stream as a pause (fallen too far behind), it waits and opens again by itself", async () => {
    const overflow = {class: "rate_limited", message: "The stream fell too far behind and was closed — open it again", stage: "admission"}
    const {api, sent, sockets} = await shownCanvas(({sub}) => picture(sub))
    const events = []
    const handle = await api.stream(PICTURED.name, PICTURED.subject, (event) => events.push(event.event))
    await eventually(() => events.length === 2)

    sockets[0].say({v: 1, type: "ended", sub: 1, error: overflow})
    await eventually(() => events.length === 3)
    assert.equal(handle.state, "unavailable")
    await eventually(() => handle.state === "live", {tries: 40, stepMs: 50})
    assert.deepEqual(events, ["schedules.changes", "snapshot", "unavailable", "resync", "schedules.changes", "snapshot"])
    assert.equal(subscribes(sent).length, 2)
    handle.close()
  })

  test("refused under a credential the shell has since replaced, it is asked again under the newest before the page hears anything", async () => {
    const {api, sent, sockets, shell} = await shownCanvas(({sub, credential}) =>
      credential === RENEWED ? picture(sub) : sub === 1 ? picture(sub) : [{...DENIALS[0], sub}]
    )
    const events = []
    const handle = await api.stream(PICTURED.name, PICTURED.subject, (event) => events.push(event.event))
    await eventually(() => events.length === 2)

    shell.postMessage(renewal())
    await tick()
    sockets[0].say({...DENIALS[0], sub: 1})
    await eventually(() => events.length === 5)

    assert.deepEqual(events, ["schedules.changes", "snapshot", "resync", "schedules.changes", "snapshot"])
    assert.equal(handle.state, "live")
    assert.deepEqual(
      subscribes(sent).map(({sub, credential}) => [sub, credential]),
      [
        [1, OPEN.credential],
        [2, RENEWED]
      ]
    )
    handle.close()
  })

  test("an open refused under a credential replaced while it was asked for is asked again under the newest", async () => {
    const {api, sent, sockets, shell} = await shownCanvas(({sub, credential}) => (credential === RENEWED ? picture(sub) : []))
    const events = []
    const opening = api.stream(PICTURED.name, PICTURED.subject, (event) => events.push(event.event))
    await eventually(() => subscribes(sent).length === 1)

    shell.postMessage(renewal())
    await tick()
    sockets[0].say({...DENIALS[0], sub: 1})
    const handle = await opening
    await eventually(() => events.length === 2)
    assert.equal(handle.state, "live")
    assert.deepEqual(subscribes(sent).map(({credential}) => credential), [OPEN.credential, RENEWED])
    handle.close()
  })

  test("a denial the page hears is told the shell once, naming nothing, whatever stream it was", async () => {
    const {api, sockets, heard} = await shownCanvas(({sub}) => picture(sub))
    const events = []
    const handles = []
    for (let i = 0; i < 2; i++) handles.push(await api.stream(PICTURED.name, PICTURED.subject, (event) => events.push(event.event)))
    await eventually(() => events.filter((event) => event === "snapshot").length === 2)

    for (const sub of [1, 2]) sockets[0].say({...DENIALS[0], sub})
    await Promise.all(handles.map((handle) => handle.closed))
    await settled({api, heard})

    const told = heard.filter(({verb}) => verb === "denied")
    assert.deepEqual(told, [{v: 1, verb: "denied", frame: CANVAS, args: {}}])
  })

  test("a denial while the canvas is hidden is told the shell once it is shown, as the page hears it", async () => {
    const {api, sockets, heard, shell} = await shownCanvas(({sub}) => picture(sub))
    const handle = await api.stream(PICTURED.name, PICTURED.subject, () => {})
    await eventually(() => handle.state === "live")

    shell.postMessage(toFrameMessage("state", CANVAS, {state: "frozen"}))
    await tick()
    sockets[0].say({...DENIALS[0], sub: 1})
    await handle.closed
    await settled({api, heard})
    assert.equal(heard.filter(({verb}) => verb === "denied").length, 0)

    shell.postMessage(toFrameMessage("state", CANVAS, {state: "live"}))
    await settled({api, heard})
    assert.equal(heard.filter(({verb}) => verb === "denied").length, 1)
  })

  for (const denial of DENIALS) {
    test(`refused under the newest credential (${denial.error.message}), it is denied and never asked for again`, async () => {
      const {api, sent, sockets, shell, endpoint} = await shownCanvas(({sub}) => picture(sub))
      const events = []
      const handle = await api.stream(PICTURED.name, PICTURED.subject, (event) => events.push(event))
      await eventually(() => events.length === 2)

      // Replaced, then refused again under the newest: asked once more, and
      // then it stands.
      shell.postMessage(renewal())
      await tick()
      endpoint.answer = ({sub}) => [{...denial, sub}]
      sockets[0].say({...denial, sub: 1})
      await handle.closed
      assert.equal(handle.state, "denied")
      assert.deepEqual(events.at(-1), {id: null, event: "denied", data: denial.error, revision: null, at: null})
      assert.equal(events.length, 3)
      assert.deepEqual(subscribes(sent).map(({credential}) => credential), [OPEN.credential, RENEWED])

      await new Promise((resolve) => setTimeout(resolve, 1100)) // sleep-ok: past the SDK's first reopen wait, to show nothing more is asked
      assert.equal(subscribes(sent).length, 2)
    })
  }
})

describe("a hidden canvas's stream opens once it is shown", () => {
  const SUSPENDED = fixture.stream_rejections.cases.find(({rejects}) => /suspended/.test(rejects.message)).answer

  // A canvas opened frozen, whose endpoint refuses its subscriptions while
  // its credential is suspended. As the shell does, `show(shell)` resumes
  // the credential and then tells the canvas `live`, and `hide(shell)`
  // suspends it and then tells it `frozen`; `states` is every state the
  // page heard.
  async function hiddenCanvas() {
    let suspended = true
    const streams = (message) => (suspended ? [{...SUSPENDED, sub: message.sub}] : fixtureStreams(message))
    const client = await canvasClient({streams})
    const states = []
    client.api.on("state", (state) => states.push(state))
    const tell = (shell, state) => {
      suspended = state === "frozen"
      shell.postMessage(toFrameMessage("state", CANVAS, {state}))
    }
    return {...client, states, show: (shell) => tell(shell, "live"), hide: (shell) => tell(shell, "frozen")}
  }

  // How an open has settled so far: `pending`, `opened`, or its rejection.
  const outcome = (promise) => {
    const read = {outcome: "pending"}
    promise.then(
      () => (read.outcome = "opened"),
      (error) => (read.outcome = `rejected ${error.code}: ${error.message}`)
    )
    return read
  }

  test("asked for before it is shown it sends nothing, and opens once, as any open, when it is shown", async () => {
    const RENEWED = "frm.v2.cmVuZXdlZC1oaWRkZW4tY2FudmFz"
    const {api, open, sockets, sent, states, show, hide} = await hiddenCanvas()
    const events = {early: [], late: []}

    // As a page asks at its load, before the handshake, and again once it
    // has heard it is frozen.
    const early = api.stream(DECLARED.name, DECLARED.subject, (event) => events.early.push(event))
    const reads = [outcome(early)]
    const shell = open([["state", {state: "frozen"}]])
    await eventually(() => states.length === 1)
    const late = api.stream(DECLARED.name, DECLARED.subject, (event) => events.late.push(event))
    reads.push(outcome(late))

    // A pair it does not declare is still refused at once.
    await assert.rejects(api.stream("executions.deltas", null, () => {}), {code: "forbidden", stage: "admission"})

    shell.postMessage({v: 1, type: CREDENTIAL, frame: CANVAS, credential: RENEWED})
    await tick()
    assert.deepEqual(states, ["frozen"])
    assert.deepEqual(
      reads.map((read) => read.outcome),
      ["pending", "pending"]
    )
    assert.equal(sockets.length, 0)

    show(shell)
    const handles = await Promise.all([early, late])
    await Promise.all(handles.map((handle) => handle.closed))

    assert.deepEqual(events, {early: canvasEventsOf(DECLARED.name), late: canvasEventsOf(DECLARED.name)})
    assert.deepEqual(paths(sockets), [SOCKET])
    assert.deepEqual(sent(), [
      {v: 1, type: "subscribe", sub: 1, credential: RENEWED, stream: DECLARED.name, subject: DECLARED.subject},
      {v: 1, type: "subscribe", sub: 2, credential: RENEWED, stream: DECLARED.name, subject: DECLARED.subject}
    ])

    // Hidden and shown again, nothing it asked for before opens again.
    hide(shell)
    show(shell)
    await eventually(() => states.length === 4)
    await tick()
    assert.deepEqual(states, ["frozen", "live", "frozen", "live"])
    assert.equal(sent().length, 2)
  })

  test("asked for while hidden again after it was shown, it waits for the next showing", async () => {
    const {api, open, sent, states, show, hide} = await hiddenCanvas()
    const shell = open([["state", {state: "frozen"}]])
    show(shell)
    await eventually(() => states.length === 2)
    await (await api.stream(DECLARED.name, DECLARED.subject, () => {})).closed
    assert.equal(sent().length, 1)

    hide(shell)
    await eventually(() => states.length === 3)
    const again = api.stream(DECLARED.name, DECLARED.subject, () => {})
    const read = outcome(again)
    await tick()
    assert.equal(read.outcome, "pending")
    assert.equal(sent().length, 1)

    show(shell)
    await (await again).closed
    assert.equal(sent().length, 2)
  })

  test("closed before it is ever shown, it has sent nothing", async () => {
    const {api, open, sockets, states} = await hiddenCanvas()
    const opened = outcome(api.stream(DECLARED.name, DECLARED.subject, () => {}))
    const shell = open([["state", {state: "frozen"}]])
    await eventually(() => states.length === 1)

    shell.close()
    await tick()
    assert.equal(opened.outcome, "pending")
    assert.equal(sockets.length, 0)
  })

  test("closed by the page while it waits to be shown, it rejects cancelled and sends nothing once shown", async () => {
    const {api, open, sockets, states, show} = await hiddenCanvas()
    const shell = open([["state", {state: "frozen"}]])
    await eventually(() => states.length === 1)
    const waiting = api.stream(DECLARED.name, DECLARED.subject, () => {})

    waiting.close()
    await assert.rejects(waiting, {code: "cancelled"})
    show(shell)
    await eventually(() => states.length === 2)
    await tick()
    assert.equal(sockets.length, 0)
  })
})

// A shown canvas's open streams when the layout hides it: the shell
// suspends its credential, so the endpoint ends each with the delivery
// vectors' suspended end, and then tells it `frozen`; the end may come
// before `frozen` or after it. Shown again, the shell resumes the
// credential and tells it `live`.
describe("a canvas hidden with its streams open has them again once it is shown", () => {
  const SUSPENDED_END = deliveryOf(4).find(({type}) => type === "ended")
  const SUSPENDED_OPEN = fixture.stream_rejections.cases.find(({why}) => why === "the frame is suspended").answer
  const DENIED = fixture.stream_rejections.cases.find(({why}) => why === "a stream the tincture does not declare").answer
  const picture = (sub) => deliveryOf(1).slice(0, 3).map((reply) => ({...reply, sub}))

  // `answer` is how the endpoint answers a subscribe while the canvas is
  // shown; hidden, it answers each as a suspended frame's.
  async function shownCanvas() {
    const endpoint = {suspended: false, answer: picture}
    const client = await canvasClient({
      block: {...OPEN.canvas, streams: [PICTURED]},
      streams: (message) =>
        message.type !== "subscribe"
          ? []
          : endpoint.suspended
            ? [{...SUSPENDED_OPEN, sub: message.sub}]
            : endpoint.answer(message.sub)
    })
    const shell = client.open(SHOWN)
    const states = []
    client.api.on("state", (state) => states.push(state))
    const tell = (state) => shell.postMessage(toFrameMessage("state", CANVAS, {state}))
    const hide = async (order) => {
      endpoint.suspended = true
      const open = subscribes(client.sent).at(-1).sub
      if (order === "frozen first") tell("frozen")
      await tick()
      client.sockets.at(-1).say({...SUSPENDED_END, sub: open})
      if (order === "end first") tell("frozen")
      await eventually(() => states.at(-1) === "frozen")
    }
    const show = () => {
      endpoint.suspended = false
      tell("live")
    }
    return {...client, endpoint, hide, show, tell, states}
  }

  for (const order of ["end first", "frozen first"]) {
    test(`hidden (${order}) it is suspended and hears nothing; shown again it opens again and hears a resync`, async () => {
      const {api, sent, sockets, hide, show} = await shownCanvas()
      const events = []
      const handle = await api.stream(PICTURED.name, PICTURED.subject, (event) => events.push(event.event))
      await eventually(() => events.length === 2)
      let closed = "pending"
      handle.closed.then(() => (closed = "resolved"), () => (closed = "rejected"))

      await hide(order)
      assert.equal(handle.state, "suspended")

      // Hidden past the SDK's first wait: nothing heard, nothing sent, not ended.
      await new Promise((resolve) => setTimeout(resolve, 1300))
      assert.equal(handle.state, "suspended")
      assert.deepEqual(events, ["schedules.changes", "snapshot"])
      assert.equal(subscribes(sent).length, 1)
      assert.equal(closed, "pending")

      show()
      await eventually(() => events.length === 5)
      assert.deepEqual(events, ["schedules.changes", "snapshot", "resync", "schedules.changes", "snapshot"])
      assert.equal(handle.state, "live")
      assert.deepEqual(
        subscribes(sent).map(({sub, stream}) => [sub, stream]),
        [
          [1, PICTURED.name],
          [2, PICTURED.name]
        ]
      )
      assert.equal(sockets.length, 1)
      assert.equal(closed, "pending")
      handle.close()
      assert.equal(handle.state, "ended")
    })
  }

  // `frozen` and the endpoint's end travel apart: from `frozen` on, a change
  // already on its way is not heard, and shown again with no end ever come,
  // the stream that missed it opens again and hears a fresh picture.
  test("a canvas hears no in-flight stream event after frozen, and shown again it hears a fresh picture", async () => {
    const {api, sent, sockets, tell, states} = await shownCanvas()
    const events = []
    const handle = await api.stream(PICTURED.name, PICTURED.subject, (event) => events.push(event.event))
    await eventually(() => events.length === 2)

    tell("frozen")
    await eventually(() => states.at(-1) === "frozen")
    const change = deliveryOf(1).find((reply) => reply.type === "event" && reply.data.status === "paused")
    sockets[0].say({...change, sub: 1})
    sockets[0].say({v: 1, type: "stale", sub: 1, at: change.data.at})
    await tick()
    assert.deepEqual(events, ["schedules.changes", "snapshot"])

    tell("live")
    await eventually(() => events.length === 5)
    assert.deepEqual(events, ["schedules.changes", "snapshot", "resync", "schedules.changes", "snapshot"])
    assert.equal(handle.state, "live")
    assert.deepEqual(
      sent().map(({type, sub}) => [type, sub]),
      [
        ["subscribe", 1],
        ["unsubscribe", 1],
        ["subscribe", 2]
      ]
    )
    assert.equal(sockets.length, 1)
    handle.close()
  })

  test("a denial while frozen is told once the canvas is shown", async () => {
    const {api, sockets, tell, states} = await shownCanvas()
    const events = []
    const handle = await api.stream(PICTURED.name, PICTURED.subject, (event) => events.push(event))
    await eventually(() => events.length === 2)

    tell("frozen")
    await eventually(() => states.at(-1) === "frozen")
    sockets[0].say({...DENIED, sub: 1})
    await handle.closed
    assert.equal(handle.state, "denied")
    await tick()
    assert.equal(events.length, 2)

    tell("live")
    await eventually(() => events.length === 3)
    assert.deepEqual(events.at(-1), {id: null, event: "denied", data: DENIED.error, revision: null, at: null})
  })

  test("a stream refused while it was hidden is denied once it is shown", async () => {
    const {api, sent, endpoint, hide, show} = await shownCanvas()
    const events = []
    const handle = await api.stream(PICTURED.name, PICTURED.subject, (event) => events.push(event))
    await eventually(() => events.length === 2)

    await hide("end first")
    endpoint.answer = (sub) => [{...DENIED, sub}]
    await new Promise((resolve) => setTimeout(resolve, 1100))
    assert.equal(handle.state, "suspended")

    show()
    await handle.closed
    assert.equal(handle.state, "denied")
    assert.deepEqual(events.at(-1), {id: null, event: "denied", data: DENIED.error, revision: null, at: null})
    assert.equal(events.length, 3)
    await new Promise((resolve) => setTimeout(resolve, 1100))
    assert.equal(subscribes(sent).length, 2)
  })
})

describe("a canvas hears what the shell tells it", () => {
  const [installed] = fixture.canvas.to_frame.valid.filter(({message}) => message.verb === "installed")
  const [covered] = fixture.canvas.to_frame.valid.filter(
    ({message}) => message.verb === "covered" && message.args.rects.length > 0
  )

  test("each of installed, posture, covered and state, as its value", async () => {
    const {api, open} = await canvasClient()
    const seen = []
    for (const event of ["installed", "posture", "covered", "state"]) {
      api.on(event, (value) => seen.push([event, value]))
    }

    open([
      ["installed", installed.message.args],
      ["posture", {posture: "hand"}],
      ["covered", covered.message.args],
      ["state", {state: "frozen"}]
    ])

    await eventually(() => seen.length === 4)
    assert.deepEqual(seen, [
      ["installed", installed.message.args.tinctures],
      ["posture", "hand"],
      ["covered", covered.message.args.rects],
      ["state", "frozen"]
    ])
  })

  test("a handler that comes late is handed the latest value first, then each after", async () => {
    const client = await canvasClient()
    const shell = client.open([
      ["posture", {posture: "desk"}],
      ["posture", {posture: "hand"}]
    ])
    await settled(client)
    await tick()

    const {api} = client
    const late = []
    api.on("posture", (value) => late.push(value))
    await tick()
    assert.deepEqual(late, ["hand"])

    shell.postMessage(toFrameMessage("posture", CANVAS, {posture: "desk"}))
    await eventually(() => late.length === 2)
    assert.deepEqual(late, ["hand", "desk"])

    // Nothing told yet: a handler hears nothing until something comes.
    const none = []
    api.on("installed", (value) => none.push(value))
    await tick()
    assert.deepEqual(none, [])
  })

  test("the function on returns stops its handler alone", async () => {
    const {api, open} = await canvasClient()
    const shell = open()
    const kept = []
    const stopped = []
    api.on("state", (value) => kept.push(value))
    const stop = api.on("state", (value) => stopped.push(value))

    shell.postMessage(toFrameMessage("state", CANVAS, {state: "frozen"}))
    await eventually(() => kept.length === 1 && stopped.length === 1)
    stop()
    shell.postMessage(toFrameMessage("state", CANVAS, {state: "live"}))
    await eventually(() => kept.length === 2)
    await tick()

    assert.deepEqual(kept, ["frozen", "live"])
    assert.deepEqual(stopped, ["frozen"])
  })

  test("what the wire refuses, another frame's, and anything told a page that is no canvas reach no handler", async () => {
    const {api, open} = await canvasClient()
    const shell = open()
    const seen = []
    api.on("posture", (value) => seen.push(value))

    shell.postMessage({v: 1, verb: "posture", frame: CANVAS, args: {posture: "lap"}})
    shell.postMessage({v: 1, verb: "posture", frame: "frm_00aa11bb22", args: {posture: "hand"}})
    shell.postMessage(toFrameMessage("posture", CANVAS, {posture: "hand"}))
    await eventually(() => seen.length === 1)
    await tick()
    assert.deepEqual(seen, ["hand"])

    const plain = await frameClient()
    const port = plain.handshake()
    const unheard = []
    plain.api.on("posture", (value) => unheard.push(value))
    port.postMessage(toFrameMessage("posture", FRAME, {posture: "hand"}))
    await tick()
    assert.deepEqual(unheard, [])
  })

  test("on takes the four events and a function", async () => {
    const {api} = await canvasClient()
    assert.throws(() => api.on("desktop", () => {}), TypeError)
    assert.throws(() => api.on("tree", () => {}), TypeError)
    assert.throws(() => api.on("posture"), TypeError)
  })
})

describe("a canvas reports its own failure, once", () => {
  const failed = (stage) => ({v: 1, verb: "failed", frame: CANVAS, args: {stage}})
  const uncaught = (message = "TypeError: x is undefined") => ({message})
  const rejected = () => ({reason: new Error("no")})

  test("an uncaught error before ready() is a failure to load", async () => {
    const {open, heard, onPageError, api} = await canvasClient()
    open()
    await eventually(() => api.frame === CANVAS)

    onPageError(uncaught())
    onPageError(uncaught())
    await eventually(() => heard.length === 1)
    await tick()
    assert.deepEqual(heard, [failed("load")])
  })

  test("an unhandled rejection before ready() is a failure to load", async () => {
    const {open, heard, onPageError, api} = await canvasClient()
    open()
    await eventually(() => api.frame === CANVAS)

    onPageError(rejected())
    await eventually(() => heard.length === 1)
    assert.deepEqual(heard, [failed("load")])
  })

  test("one while the page loads, before its handshake, is reported once the canvas is open, and its ready() never", async () => {
    const {open, heard, onPageError, api} = await canvasClient()
    onPageError(uncaught())
    api.ready()
    api.open("t:local.weather-lookup")

    open()
    await eventually(() => heard.length === 2)
    await tick()
    assert.deepEqual(heard, [
      failed("load"),
      {v: 1, verb: "open", frame: CANVAS, args: {ref: "t:local.weather-lookup", call: heard[1].args.call}}
    ])
  })

  test("an uncaught error or an unhandled rejection after ready() is no failure: nothing is reported", async () => {
    const {open, heard, onPageError, api} = await canvasClient()
    open()
    api.ready()
    await eventually(() => heard.length === 1)

    onPageError(uncaught())
    onPageError(rejected())
    await tick()
    assert.deepEqual(heard, [{v: 1, verb: "ready", frame: CANVAS, args: {}}])
  })

  test("ready() then an error, both before the handshake: only ready arrives", async () => {
    const {open, heard, onPageError, api} = await canvasClient()
    api.ready()
    onPageError(uncaught())
    open()
    await eventually(() => heard.length === 1)
    await tick()
    assert.deepEqual(heard, [{v: 1, verb: "ready", frame: CANVAS, args: {}}])
  })

  test("a canvas the shell holds frozen still posts its ready and its failure, which no showing replays", async () => {
    for (const report of ["ready", "failed"]) {
      const {open, heard, onPageError, api} = await canvasClient()
      const states = []
      api.on("state", (state) => states.push(state))
      const shell = open([["state", {state: "live"}]])

      shell.postMessage(toFrameMessage("state", CANVAS, {state: "frozen"}))
      await eventually(() => states.at(-1) === "frozen")

      if (report === "failed") onPageError(uncaught())
      else api.ready()
      const expected = report === "failed" ? failed("load") : {v: 1, verb: "ready", frame: CANVAS, args: {}}
      await eventually(() => heard.at(-1)?.verb === report)
      assert.deepEqual(heard.at(-1), expected)

      // Shown again, the page posts nothing more: the report it made while
      // hidden is the only one.
      const count = heard.length
      shell.postMessage(toFrameMessage("state", CANVAS, {state: "live"}))
      await eventually(() => states.at(-1) === "live")
      await tick()
      assert.equal(heard.length, count, report)
    }
  })

  test("the browser's ResizeObserver loop reports are no failure; any other error after them still is", async () => {
    const {open, heard, onPageError} = await canvasClient()
    open()

    onPageError(uncaught("ResizeObserver loop completed with undelivered notifications."))
    onPageError(uncaught("ResizeObserver loop limit exceeded"))
    await tick()
    assert.equal(heard.length, 0)

    // Only those two: a message that merely names ResizeObserver is a failure.
    onPageError(uncaught("ResizeObserver is not defined"))
    await eventually(() => heard.length === 1)
    assert.deepEqual(heard, [failed("load")])
  })

  test("an error whose message is not one of those two, whole, is a failure, though it contains one", async () => {
    for (const message of [
      "Uncaught Error: Saving failed after ResizeObserver loop limit exceeded",
      "Uncaught ResizeObserver loop limit exceeded",
      "ResizeObserver loop limit exceeded.",
      "ResizeObserver loop completed with undelivered notifications",
      "ResizeObserver loop completed with undelivered notifications. Saving failed"
    ]) {
      const {open, heard, onPageError} = await canvasClient()
      open()

      onPageError({type: "error", message, error: new Error("Saving failed")})
      await eventually(() => heard.length === 1)
      assert.deepEqual(heard, [failed("load")], message)
    }
  })

  test("before ready() too, a ResizeObserver loop report is no failure, and the canvas still becomes ready", async () => {
    const {open, heard, onPageError, api} = await canvasClient()
    open()
    onPageError(uncaught("ResizeObserver loop completed with undelivered notifications."))
    api.ready()
    await eventually(() => heard.length === 1)
    await tick()
    assert.deepEqual(heard, [{v: 1, verb: "ready", frame: CANVAS, args: {}}])
  })
})

// ---- a canvas's verbs and what its open tells it --------------------------------

describe("a canvas's verbs and data", () => {
  const answerOn = (port, verb, args) => port.postMessage(toFrameMessage(verb, CANVAS, args))
  const sent = (heard, verb) => heard.filter((message) => message.verb === verb)

  test("its preferences, appearance and person come with its open, read through canvas and its event", async () => {
    const {api, open} = await canvasClient()
    const seen = []
    api.on("canvas", (canvas) => seen.push(canvas))
    assert.equal(api.canvas, null)

    open(SHOWN)
    await eventually(() => seen.length === 1)

    const expected = {prefs: OPEN.canvas.prefs, appearance: OPEN.canvas.appearance, person: OPEN.canvas.person}
    assert.deepEqual({...api.canvas}, expected)
    assert.deepEqual({...seen[0]}, expected)
    assert.equal(api.desktop, undefined)
  })

  // Light or dark by the person's choice: a page that declared both schemes
  // wears the one it is told, and no other page is touched.
  const page = (client, declared, readyState = "complete") => {
    const root = {style: {}}
    const listeners = []
    client.win.document = {documentElement: root, readyState, addEventListener: (type, fn) => listeners.push([type, fn])}
    client.win.getComputedStyle = () => ({colorScheme: root.style.colorScheme || declared})
    const parsed = () => {
      client.win.document.readyState = "interactive"
      for (const [type, fn] of listeners.splice(0)) if (type === "DOMContentLoaded") fn()
    }
    return {root, parsed, listeners}
  }
  const told = (mode) => ({...OPEN.canvas, appearance: {...OPEN.canvas.appearance, mode}})
  const other = OPEN.canvas.appearance.mode === "dark" ? "light" : "dark"

  test("a page that declared both schemes wears the mode it is told, at its open and at each change", async () => {
    const client = await canvasClient()
    const {root} = page(client, "light dark")
    const seen = []
    client.api.on("canvas", (canvas) => seen.push(canvas))
    const port = client.open(SHOWN)
    await eventually(() => seen.length === 1)
    assert.equal(root.style.colorScheme, OPEN.canvas.appearance.mode)

    // The person chose the other, or left it to a system that shows it:
    // the shell tells the mode again, and the declaration is not read anew.
    port.postMessage(toFrameMessage("canvas", CANVAS, told(other)))
    await eventually(() => seen.length === 2)
    assert.equal(root.style.colorScheme, other)
    port.postMessage(toFrameMessage("canvas", CANVAS, told(OPEN.canvas.appearance.mode)))
    await eventually(() => seen.length === 3)
    assert.equal(root.style.colorScheme, OPEN.canvas.appearance.mode)
  })

  test("a page that declared one scheme, or none, is left as it was made", async () => {
    for (const declared of ["dark", "light", "normal", "", "only light"]) {
      const client = await canvasClient()
      const {root} = page(client, declared)
      const seen = []
      client.api.on("canvas", (canvas) => seen.push(canvas))
      const port = client.open(SHOWN)
      await eventually(() => seen.length === 1)
      port.postMessage(toFrameMessage("canvas", CANVAS, told(other)))
      await eventually(() => seen.length === 2)
      assert.deepEqual(root.style, {}, JSON.stringify(declared))
    }
  })

  test("the declaration is read once the document has parsed, its stylesheet with it, never before", async () => {
    const client = await canvasClient()
    const {root, parsed, listeners} = page(client, "light dark", "loading")
    const seen = []
    client.api.on("canvas", (canvas) => seen.push(canvas))
    const port = client.open(SHOWN)
    await eventually(() => seen.length === 1)
    port.postMessage(toFrameMessage("canvas", CANVAS, told(other)))
    await eventually(() => seen.length === 2)
    assert.deepEqual(root.style, {}, "nothing set while the page loads")
    assert.equal(listeners.length, 1, "one wait, however often it is told")
    parsed()
    assert.equal(root.style.colorScheme, other, "the latest mode told")
  })

  test("a page with no document to set, as the SDK's own tests run it, is told as before", async () => {
    const {api, open} = await canvasClient()
    const seen = []
    api.on("canvas", (canvas) => seen.push(canvas))
    open(SHOWN)
    await eventually(() => seen.length === 1)
    assert.equal(api.canvas.appearance.mode, OPEN.canvas.appearance.mode)
  })

  // L6: the person's zone moved on another screen: a later open moves the
  // canvas's appearance alone, and its event says it.
  test("a later open moves its appearance alone, which canvas and its event read", async () => {
    const {api, open} = await canvasClient()
    const seen = []
    api.on("canvas", (canvas) => seen.push(canvas))
    const port = open(SHOWN)
    await eventually(() => seen.length === 1)

    const appearance = {...OPEN.canvas.appearance, time_zone: "Pacific/Auckland"}
    const person = {name: "Someone else"}
    port.postMessage(toFrameMessage("canvas", CANVAS, {...OPEN.canvas, appearance, person}))
    await eventually(() => seen.length === 2)

    const expected = {prefs: OPEN.canvas.prefs, appearance, person: OPEN.canvas.person}
    assert.deepEqual({...api.canvas}, expected)
    assert.deepEqual({...seen[1]}, expected)
  })

  test("an open posts the wire's message under its call and settles with the shell's answer", async () => {
    const client = await canvasClient()
    const port = client.open(SHOWN)
    const {api, heard} = client

    const opened = api.open("t:local.weather-lookup")
    const cancelled = api.open("t:local.vault", {kind: "run", id: "exec_1"})
    const refused = api.open("t:local.nobody")
    await eventually(() => sent(heard, "open").length === 3)
    const [first, second, third] = sent(heard, "open").map(({args}) => args)
    assert.deepEqual(second, {ref: "t:local.vault", subject: {kind: "run", id: "exec_1"}, call: first.call + 1})

    answerOn(port, "opened", {call: second.call, outcome: "cancelled"})
    answerOn(port, "opened", {call: first.call, outcome: "opened"})
    answerOn(port, "opened", {call: third.call, outcome: "refused", reason: "not_found"})
    assert.deepEqual({...(await opened)}, {outcome: "opened"})
    assert.deepEqual({...(await cancelled)}, {outcome: "cancelled"})
    assert.deepEqual({...(await refused)}, {outcome: "refused", reason: "not_found"})
  })

  test("a write of the preferences settles with the answer, and canvas follows the document the shell holds", async () => {
    const client = await canvasClient()
    const port = client.open(SHOWN)
    const {api, heard} = client
    const seen = []
    api.on("canvas", (canvas) => seen.push(canvas))
    await eventually(() => seen.length === 1)

    const writing = api.prefs({widgets: {runs: {on: false}}})
    await eventually(() => sent(heard, "prefs").length === 1)
    assert.deepEqual(sent(heard, "prefs")[0].args, {document: {widgets: {runs: {on: false}}}, call: 1})

    const current = {widgets: {runs: {on: true}, apps: {on: false}}, canvas: {}}
    answerOn(port, "prefs", {call: 1, outcome: "stale", document: current, revision: 8})
    assert.deepEqual({...(await writing)}, {outcome: "stale", document: current, revision: 8})
    await eventually(() => seen.length === 2)
    assert.deepEqual(api.canvas.prefs, {document: current, revision: 8})

    await assert.rejects(api.prefs([]), {code: "invalid_argument"})
  })

  test("a cancelled later write cannot answer an earlier write still pending", async () => {
    const client = await canvasClient()
    const port = client.open(SHOWN)
    const {api, heard} = client
    const document = {widgets: {runs: {on: false}}, canvas: {}}

    const first = api.prefs({widgets: document.widgets})
    const second = api.prefs({widgets: {apps: {on: false}}})
    await eventually(() => sent(heard, "prefs").length === 2)
    const [one, two] = sent(heard, "prefs").map(({args}) => args.call)

    // The second is told it did not run before the first's write is answered.
    answerOn(port, "prefs", {call: two, outcome: "cancelled", ...OPEN.canvas.prefs})
    answerOn(port, "prefs", {call: one, outcome: "saved", document, revision: 1})

    assert.deepEqual(
      (await Promise.all([first, second])).map(({outcome}) => outcome),
      ["saved", "cancelled"]
    )
  })

  test("stale completed prefs call cannot roll back a later saved revision", async () => {
    const client = await canvasClient()
    const port = client.open(SHOWN)
    const {api, heard} = client
    const seen = []
    api.on("canvas", (canvas) => seen.push(canvas))
    await eventually(() => seen.length === 1)
    const older = {widgets: {runs: {on: false}}, canvas: {}}
    const newer = {widgets: {runs: {on: true}}, canvas: {}}

    const first = api.prefs(older)
    await eventually(() => sent(heard, "prefs").length === 1)
    const one = sent(heard, "prefs")[0].args.call
    answerOn(port, "prefs", {call: one, outcome: "saved", document: older, revision: 4})
    await first
    const second = api.prefs(newer)
    await eventually(() => sent(heard, "prefs").length === 2)
    answerOn(port, "prefs", {call: sent(heard, "prefs")[1].args.call, outcome: "saved", document: newer, revision: 5})
    await second
    await eventually(() => seen.length === 3)

    // The first write's answer comes again.
    answerOn(port, "prefs", {call: one, outcome: "saved", document: older, revision: 4})
    await tick()
    assert.deepEqual(api.canvas.prefs, {document: newer, revision: 5})
    assert.equal(seen.length, 3)
  })

  test("unknown prefs reply leaves canvas and canvas events untouched", async () => {
    const client = await canvasClient()
    const port = client.open(SHOWN)
    const {api} = client
    const seen = []
    api.on("canvas", (canvas) => seen.push(canvas))
    await eventually(() => seen.length === 1)
    const before = {...api.canvas}

    const document = {widgets: {runs: {on: false}}, canvas: {}}
    answerOn(port, "prefs", {call: 999, outcome: "saved", document, revision: 99})
    await tick()
    assert.deepEqual({...api.canvas}, before)
    assert.equal(seen.length, 1)
  })

  test("settings and an open on a subject post the wire's messages; an open on a subject outside it posts nothing", async () => {
    const client = await canvasClient()
    client.open(SHOWN)
    const {api, heard} = client
    const subject = {kind: "run", id: "exec_0190f3a2"}

    const atRecord = fixture.shell.find(({verb, message}) => verb === "settings" && "ref" in message.args).message.args

    api.settings("schedules")
    api.settings(atRecord.page, atRecord.ref)
    await assert.rejects(api.open("t:local.runs", {kind: "url", id: "x"}), {code: "invalid_argument"})
    api.open("t:local.runs", subject)
    await settled(client)

    const asked = heard.filter(({verb}) => ["settings", "open"].includes(verb))
    assert.deepEqual(
      asked.map(({verb, args}) => [verb, args]),
      [
        ["settings", {page: "schedules"}],
        ["settings", atRecord],
        ["open", {ref: "t:local.runs", subject, call: asked[2].args.call}]
      ]
    )
  })

  test("an app opened on a subject reads it; a page that is no canvas writes nothing", async () => {
    const {api, onWindowMessage, win} = await frameClient()
    const channel = new MessageChannel()
    cleanups.push(() => channel.port1.close())
    const heard = []
    channel.port1.onmessage = (event) => heard.push(event.data)
    const subject = {kind: "thread", id: "thr_0190f3a2"}

    onWindowMessage({source: win.parent, data: {v: 1, type: HANDSHAKE, frame: FRAME}, ports: [channel.port2]})
    channel.port1.postMessage(toFrameMessage("subject", FRAME, subject))
    channel.port1.postMessage({v: 1, type: CREDENTIAL, frame: FRAME, credential: CREDENTIAL_VALUE})
    await eventually(() => api.frame === FRAME && api.subject !== null)

    assert.deepEqual({...api.subject}, subject)
    assert.deepEqual({...(await api.prefs({widgets: {}}))}, {outcome: "cancelled"})
    api.ready()
    await eventually(() => heard.length === 1)
    assert.deepEqual(heard, [{v: 1, verb: "ready", frame: FRAME, args: {}}])
  })
})

// ---- a request for the person, from an app's frame -------------------------------

describe("a request asks the person from an app's frame, and from a canvas's sends nothing", () => {
  const [ASK] = fixture.shell.filter(({verb}) => verb === "request").map(({message}) => message)
  const [{acts: ACTS}] = fixture.shell.filter(({verb}) => verb === "card").map(({message}) => message.args)
  // The fixture's answers to an app frame's request, both under one call.
  const APP_ANSWERS = fixture.canvas.to_frame.valid
    .map(({message}) => message)
    .filter(({verb, frame}) => frame === FRAME && ANSWER_OF.request.includes(verb))
  const [{args: {request: REQUEST_ID}}] = APP_ANSWERS
  const OTHER_ID = "req_0000000000000000"
  const answerOn = (port, verb, args, frame = CANVAS) => port.postMessage(toFrameMessage(verb, frame, args))
  const sent = (heard, verbs) => heard.filter(({verb}) => verbs.includes(verb))
  const flush = () => new Promise((resolve) => setImmediate(resolve))

  // An app frame's SDK with its port open, and every message it posts.
  async function appClient() {
    const client = await frameClient()
    const port = client.handshake()
    const heard = []
    port.onmessage = (event) => heard.push(event.data)
    await eventually(() => client.api.frame === FRAME)
    return {...client, port, heard}
  }

  test("an app's write and send go nowhere but take their calls; its request is the wire's, hears requested and settles with decided", async () => {
    assert.deepEqual(
      APP_ANSWERS.map(({verb}) => verb),
      ["requested", "decided"]
    )
    const [requested, decided] = APP_ANSWERS
    const {api, port, heard} = await appClient()

    assert.deepEqual({...(await api.prefs({widgets: {}}))}, {outcome: "cancelled"})
    assert.deepEqual({...(await api.card(ACTS))}, {outcome: "cancelled"})
    const asking = api.request(ASK.args.operation, ASK.args.args)
    await eventually(() => heard.length === 1)
    assert.deepEqual(heard, [{...ASK, args: {...ASK.args, call: requested.args.call}}])

    port.postMessage(requested)
    assert.equal(await asking.requested, requested.args.request)
    port.postMessage(decided)
    assert.deepEqual({...(await asking)}, {outcome: "approved"})
  })

  test("a request decided before the person is asked settles with it, its requested null; another call's, verb's or frame's answer settles nothing", async () => {
    const {api, port, heard} = await appClient()
    const asking = api.request(ASK.args.operation, ASK.args.args)
    await eventually(() => heard.length === 1)
    const {call} = heard[0].args
    assert.deepEqual(heard[0].args, {operation: ASK.args.operation, args: ASK.args.args, call})

    answerOn(port, "card", {call, outcome: "accepted"}, FRAME)
    answerOn(port, "prefs", {call, outcome: "saved", document: {}, revision: 1}, FRAME)
    answerOn(port, "decided", {call: call + 1, outcome: "approved"}, FRAME)
    answerOn(port, "decided", {call, outcome: "approved"}, "frm_02b10aaa3f5e")
    port.postMessage({v: 1, verb: "decided", frame: FRAME, args: {call, outcome: "approved", reason: "declined"}})
    port.postMessage({v: 1, verb: "requested", frame: FRAME, args: {call, request: "sch_1"}})
    answerOn(port, "decided", {call, outcome: "refused", reason: "declined"}, FRAME)

    assert.deepEqual({...(await asking)}, {outcome: "refused", reason: "declined"})
    assert.equal(await asking.requested, null)
  })

  test("a canvas numbers its opens, writes and sends from one count", async () => {
    const client = await canvasClient()
    const port = client.open(SHOWN)
    const {api, heard} = client

    const opening = api.open("t:local.vault")
    const writing = api.prefs({widgets: {}})
    const sending = api.card(ACTS)
    await eventually(() => sent(heard, ["open", "prefs", "card"]).length === 3)
    assert.deepEqual(
      sent(heard, ["open", "prefs", "card"]).map(({verb, args}) => [verb, args.call]),
      [
        ["open", 1],
        ["prefs", 2],
        ["card", 3]
      ]
    )

    answerOn(port, "card", {call: 3, outcome: "accepted"})
    answerOn(port, "opened", {call: 1, outcome: "opened"})
    answerOn(port, "prefs", {call: 2, outcome: "saved", document: {widgets: {}}, revision: 1})
    assert.deepEqual({...(await opening)}, {outcome: "opened"})
    assert.equal((await writing).outcome, "saved")
    assert.deepEqual({...(await sending)}, {outcome: "accepted"})
  })

  test("a canvas's request sends nothing and settles cancelled at once, before its open as after; it has no press and no grant", async () => {
    const client = await canvasClient()
    const {api, heard} = client
    const started = Date.now()
    const early = api.request(ASK.args.operation, ASK.args.args)
    client.open(SHOWN)
    await eventually(() => api.frame === CANVAS)
    const late = api.request(ASK.args.operation, ASK.args.args)

    for (const asking of [early, late]) {
      assert.deepEqual({...(await asking)}, {outcome: "cancelled"})
      assert.equal(await asking.requested, null)
    }
    assert.ok(Date.now() - started < 1000)
    assert.equal(api.press, undefined)
    assert.equal(api.grant, undefined)
    // The positive control: a verb after them arrives, alone.
    await settled(client)
    assert.deepEqual(heard, [{v: 1, verb: "ready", frame: CANVAS, args: {}}])
  })

  test("outside a frame a request is cancelled; arguments outside the wire are refused before anything is sent", async () => {
    const outside = await frameClient({framed: false})
    const cancelled = outside.api.request(ASK.args.operation, ASK.args.args)
    assert.deepEqual({...(await cancelled)}, {outcome: "cancelled"})
    assert.equal(await cancelled.requested, null)

    const {api, heard} = await appClient()
    const refused = [
      ["Schedule Create", {}],
      ["schedule", {}],
      ["schedule.create", ["digest"]],
      ["schedule.create", null],
      ["grant", {ref: "r:local.openai"}],
      [7, {}]
    ]
    for (const [operation, args] of refused) {
      const handle = api.request(operation, args)
      await assert.rejects(handle, {code: "invalid_argument"}, JSON.stringify([operation, args]))
      assert.equal(await handle.requested, null)
    }
    // The positive control: a verb after them arrives, alone.
    api.ready()
    await eventually(() => heard.length === 1)
    assert.deepEqual(heard, [{v: 1, verb: "ready", frame: FRAME, args: {}}])
  })

  test("an unanswered request settles refused uncertain after 30 s; once the person is asked, it waits 10 minutes", async (t) => {
    const {api, port, heard} = await appClient()
    const ANSWER_MS = 30_000
    const DECISION_MS = 10 * 60_000

    t.mock.timers.enable({apis: ["setTimeout"]})
    try {
      const outcomes = new Map()
      const watch = (name, handle) => handle.then((answer) => outcomes.set(name, {...answer}))
      const drained = async (check) => {
        for (let i = 0; i < 100 && !check(); i++) await flush()
        assert.ok(check(), "the condition never held")
      }

      const unanswered = api.request(ASK.args.operation, ASK.args.args)
      const asked = api.request(ASK.args.operation, ASK.args.args)
      const approved = api.request(ASK.args.operation, ASK.args.args)
      for (const [name, handle] of Object.entries({unanswered, asked, approved})) watch(name, handle)
      await drained(() => sent(heard, ["request"]).length === 3)
      const [, two, three] = sent(heard, ["request"]).map(({args}) => args.call)

      // The port delivers in order: once the second hears its id, the third has heard its own.
      answerOn(port, "requested", {call: three, request: OTHER_ID}, FRAME)
      answerOn(port, "requested", {call: two, request: REQUEST_ID}, FRAME)
      assert.equal(await asked.requested, REQUEST_ID)

      t.mock.timers.tick(ANSWER_MS - 1)
      await flush()
      assert.equal(outcomes.size, 0)
      t.mock.timers.tick(1)
      await drained(() => outcomes.size === 1)
      assert.deepEqual(outcomes.get("unanswered"), {outcome: "refused", reason: "uncertain"})
      assert.equal(await unanswered.requested, null)

      t.mock.timers.tick(DECISION_MS - ANSWER_MS - 1)
      await flush()
      assert.equal(outcomes.size, 1)
      answerOn(port, "decided", {call: three, outcome: "approved"}, FRAME)
      await drained(() => outcomes.has("approved"))
      assert.deepEqual(outcomes.get("approved"), {outcome: "approved"})

      t.mock.timers.tick(1)
      await drained(() => outcomes.has("asked"))
      assert.deepEqual(outcomes.get("asked"), {outcome: "refused", reason: "uncertain"})
    } finally {
      t.mock.timers.reset()
    }
  })
})

// ---- a canvas's thread, its files and its acts on cards ---------------------------

describe("a canvas reads its thread, shows a file and sends acts on cards", () => {
  const answerOn = (port, verb, args) => port.postMessage(toFrameMessage(verb, CANVAS, args))
  const sent = (heard, verb) => heard.filter((message) => message.verb === verb)
  const flush = () => new Promise((resolve) => setImmediate(resolve))
  const BOUND = fixture.canvas.handshake.valid.find(({reply}) => reply.canvas.thread?.kind === "workspace").reply.canvas
  const SHOW = fixture.shell.find(({verb}) => verb === "show").message.args
  const [SEND, ONE] = fixture.shell.filter(({verb}) => verb === "card").map(({message}) => message.args)
  const dismissals = (count) =>
    Array.from({length: count}, (_, i) => ({card: `msg_0190f3a2-7b1c-7d2e-8f3a-${String(i).padStart(12, "0")}`, act: "dismiss"}))

  test("a canvas's open carrying its thread is read as cyfr.thread; one bound to none reads null", async () => {
    const bound = await canvasClient({block: BOUND})
    assert.equal(bound.api.thread, null)
    bound.open(SHOWN)
    await settled(bound)
    assert.deepEqual({...bound.api.thread}, BOUND.thread)
    assert.ok(Object.isFrozen(bound.api.thread))

    const unbound = await canvasClient()
    unbound.open(SHOWN)
    await settled(unbound)
    assert.equal(unbound.api.thread, null)
  })

  test("show posts the wire's show over the shell's port and answers nothing", async () => {
    const client = await canvasClient()
    client.open(SHOWN)
    const {api, heard} = client

    assert.equal(api.show(SHOW.file), undefined)
    await eventually(() => sent(heard, "show").length === 1)
    assert.deepEqual(sent(heard, "show"), [{v: 1, verb: "show", frame: CANVAS, args: SHOW}])
  })

  test("card posts its acts under its call, and settles with the answer under its call, a refusal's entry among it", async () => {
    const client = await canvasClient()
    const port = client.open(SHOWN)
    const {api, heard} = client

    const refused = api.card(SEND.acts)
    const accepted = api.card(ONE.acts)
    const many = dismissals(200)
    const whole = api.card(many)
    await eventually(() => sent(heard, "card").length === 3)
    const [first, second, third] = sent(heard, "card").map(({args}) => args)
    assert.deepEqual(first, {acts: SEND.acts, call: first.call})
    assert.deepEqual(second, {acts: ONE.acts, call: first.call + 1})
    // A list of 200 is sent whole: the send has no count.
    assert.deepEqual(third, {acts: many, call: first.call + 2})

    answerOn(port, "card", {call: second.call, outcome: "accepted"})
    answerOn(port, "card", {call: third.call, outcome: "cancelled"})
    answerOn(port, "card", {call: first.call, outcome: "refused", reason: "not_found", at: 2})
    assert.deepEqual({...(await accepted)}, {outcome: "accepted"})
    assert.deepEqual({...(await whole)}, {outcome: "cancelled"})
    assert.deepEqual({...(await refused)}, {outcome: "refused", reason: "not_found", at: 2})
  })

  test("a send no answer reaches settles refused uncertain after 30 s, with no entry named", async (t) => {
    const client = await canvasClient()
    client.open(SHOWN)
    const {api, heard} = client
    await settled(client)

    t.mock.timers.enable({apis: ["setTimeout"]})
    try {
      let outcome = null
      api.card(ONE.acts).then((answer) => (outcome = {...answer}))
      for (let i = 0; i < 100 && sent(heard, "card").length === 0; i++) await flush()
      assert.equal(sent(heard, "card").length, 1)

      t.mock.timers.tick(30_000 - 1)
      await flush()
      assert.equal(outcome, null)
      t.mock.timers.tick(1)
      for (let i = 0; i < 100 && outcome === null; i++) await flush()
      assert.deepEqual(outcome, {outcome: "refused", reason: "uncertain"})
    } finally {
      t.mock.timers.reset()
    }
  })

  test("acts outside the wire's three shapes reject invalid_argument and send nothing", async () => {
    const client = await canvasClient()
    client.open(SHOWN)
    const {api, heard} = client
    // The fixture's refused sends whose acts alone are wrong.
    const refused = fixture.shell_invalid
      .filter(({message: {verb, args}}) => verb === "card" && Object.keys(args).sort().join() === "acts,call" && args.call === 10)
      .map(({why, message}) => [why, message.args.acts])
    const whys = refused.map(([why]) => why)
    for (const why of [
      "a send with no acts",
      "a send naming a card twice",
      "a send with an act outside the three",
      "a change that sets another field",
      "a change that sets nothing",
      "an answer without its question",
      "an answer by a press",
      "an answer whose words are 4,097 emoji, each one code point and two UTF-16 units",
      "an answer whose words are 2,049 letters with a combining acute, 4,098 code points"
    ]) {
      assert.ok(whys.includes(why), why)
    }

    for (const [why, acts] of [
      ...refused,
      ["no list", undefined],
      ["one act, not a list", ONE.acts[0]],
      // An empty slot is sent as null, which no act is.
      ["a list with an empty slot", Array(1)]
    ]) {
      await assert.rejects(api.card(acts), {code: "invalid_argument"}, why)
    }
    // The positive control: a verb after them arrives, and no send did.
    await settled(client)
    assert.deepEqual(sent(heard, "card"), [])
  })

  test("a page that is no canvas has none of the three: no thread, show sends nothing, card did not run", async () => {
    const {api, handshake} = await frameClient()
    const shell = handshake()
    const received = []
    shell.onmessage = (event) => received.push(event.data)
    await eventually(() => api.frame === FRAME)

    assert.equal(api.thread, null)
    api.show(SHOW.file)
    assert.deepEqual({...(await api.card(ONE.acts))}, {outcome: "cancelled"})
    api.ready()
    await eventually(() => received.length === 1)
    await new Promise((resolve) => setTimeout(resolve, 20))
    assert.deepEqual(received, [{v: 1, verb: "ready", frame: FRAME, args: {}}])
  })
})

// ---- a frame's scope: its kept keys and its tells ---------------------------------

// The vector of a scope's state and tells: what a frame sends, and the
// endpoint's answers to its puts (by their call) and its subscriptions (1
// to `frame.state`, 2 to `frame.told`, 3 to an emptied `frame.state`).
const STATE = fixture.state
const SHARED = fixture.shared.handshake.valid[0].reply.canvas
const [PUT_FIRST, PUT_STALE, PUT_GONE, TELL] = STATE.from_frame
const stateOf = (sub) => STATE.to_frame.filter((message) => message.sub === sub)
const putAnswer = (call) => STATE.to_frame.find((message) => message.call === call && !("sub" in message))
const STATE_PICTURE = stateOf(1).slice(0, 4)
const PICTURE_REVISION = STATE_PICTURE[3].revision

// The endpoint of a scope: `frame.state` is answered `state`, `frame.told`
// `told`, each under the number the frame gave it, and a put its vector
// answer by its call, unless `puts` is false.
function scopeEndpoint({state = stateOf(1), told = stateOf(2), puts = true} = {}) {
  return (message) => {
    if (message.type === "put") return puts ? [putAnswer(message.call)] : []
    if (message.type !== "subscribe") return []
    const replies = {"frame.state": state, "frame.told": told}[message.stream] || []
    return replies.map((reply) => ({...reply, sub: message.sub}))
  }
}

// A heard item of `frame.state`, as the handler hears it.
const stateItem = ({data}) => ({id: null, event: "frame.state", data, revision: data.revision, at: data.at})
const stateEvent = (kind, key, revision, value = 1) => ({
  v: 1,
  type: "event",
  sub: 1,
  stream: "frame.state",
  subject: null,
  id: null,
  data: {kind, key, value, revision, by: "usr_0190f3a2-7b1c-7d2e-8f3a-1b2c3d4e5f70", by_kind: "person", at: "2026-12-10T09:40:00.000000Z"}
})

// A scope's streams are read alike on an app's frame and on a canvas's.
const scopeFrames = {
  "an app's frame": async (streams) => {
    const client = await frameClient({streams})
    client.handshake()
    return client
  },
  "a canvas's frame": async (streams) => {
    const client = await canvasClient({block: SHARED, streams})
    client.open(SHOWN)
    return client
  }
}

describe("a frame keeps values of its scope and tells its other screens", () => {
  test("a put carries the page's base and send, and settles with its answer by its call", async () => {
    const {api, handshake, sockets} = await frameClient({streams: scopeEndpoint()})
    handshake()
    await api.stream("frame.state", null, () => {})

    const saved = api.put(PUT_FIRST.key, PUT_FIRST.value, {base: PUT_FIRST.base})
    const stale = api.put(PUT_STALE.key, PUT_STALE.value, {base: PUT_STALE.base, send: true})
    const gone = api.put(PUT_GONE.key, PUT_GONE.value, {base: PUT_GONE.base})
    assert.deepEqual({...(await saved)}, {outcome: "saved", revision: putAnswer(1).revision})
    assert.deepEqual({...(await stale)}, {outcome: "refused", reason: "stale", revision: putAnswer(2).revision, value: putAnswer(2).value})
    // A key absent at commit: revision 0 and no value.
    assert.deepEqual({...(await gone)}, {outcome: "refused", reason: "stale", revision: 0})
    assert.deepEqual(
      sockets[0].sent.filter(({type}) => type === "put"),
      [PUT_FIRST, PUT_STALE, PUT_GONE]
    )

    // Every other refusal is its reason alone: the vector answers calls 4 on
    // with one each, in `put_refusals`' order.
    for (const reason of STATE.put_refusals.filter((reason) => reason !== "stale")) {
      assert.deepEqual({...(await api.put("k", 1, {base: 0}))}, {outcome: "refused", reason})
    }
  })

  test("the SDK sends none of the puts and tells the wire refuses: each a page can write rejects invalid_argument and sends nothing", async () => {
    const {api, handshake, sockets} = await frameClient({streams: scopeEndpoint()})
    handshake()
    await api.stream("frame.state", null, () => {})
    await api.stream("frame.told", null, () => {})
    const sent = () => sockets[0].sent.filter(({type}) => type === "put" || type === "tell")

    for (const {why, message, sdk} of STATE.refused) {
      const before = sent().length
      const options = Object.fromEntries(["base", "send"].filter((field) => field in message).map((field) => [field, message[field]]))
      const asked = message.type === "put" ? api.put(message.key, message.value, options) : api.tell(message.value)
      if (sdk === undefined) {
        await assert.rejects(asked, {code: "invalid_argument"}, why)
        assert.equal(sent().length, before, why)
      } else {
        // A case a page cannot write, as the vector says: what it can write
        // of it is sent as the encoder writes it, never as the case.
        await asked
        await eventually(() => sent().length === before + 1)
        assert.notDeepEqual(sent()[before], message, why)
      }
    }

    // A put's call names no base the SDK fills in: one without, or with no options, is refused.
    for (const [why, args] of [
      ["no base", ["draft", 1, {}]],
      ["no options", ["draft", 1]],
      ["a base that is text", ["draft", 1, {base: "3"}]]
    ]) {
      await assert.rejects(api.put(...args), {code: "invalid_argument"}, why)
    }
    assert.equal(sent().length, STATE.refused.filter(({sdk}) => sdk !== undefined).length)
  })

  test("a value JSON cannot carry is refused in the page and nothing is sent: never a removal", async () => {
    const {api, handshake, sockets} = await frameClient({streams: scopeEndpoint()})
    handshake()
    await api.stream("frame.state", null, () => {})
    await api.stream("frame.told", null, () => {})

    const cycle = {a: 1}
    cycle.self = cycle
    for (const [why, value] of [
      ["NaN", NaN],
      ["an infinity", Infinity],
      ["a negative infinity", -Infinity],
      ["a function", () => 1],
      ["a symbol", Symbol("s")],
      ["a bigint", 1n],
      ["a cycle", cycle],
      ["NaN inside an object", {total: NaN}],
      ["undefined inside an object", {total: undefined}],
      ["undefined inside a list", [1, undefined]],
      ["a function inside a list", [() => 1]]
    ]) {
      await assert.rejects(api.put("total", value, {base: 7}), {code: "invalid_argument"}, `put: ${why}`)
      await assert.rejects(api.tell(value), {code: "invalid_argument"}, `tell: ${why}`)
    }
    assert.deepEqual(sockets[0].sent.filter(({type}) => type === "put" || type === "tell"), [])

    // The positive control: null is a removal, sent as it is given.
    await api.put("total", null, {base: 7})
    assert.deepEqual(
      sockets[0].sent.filter(({type}) => type === "put"),
      [{v: 1, type: "put", call: sockets[0].sent.find(({type}) => type === "put").call, key: "total", value: null, base: 7, send: false}]
    )
  })

  // A frame whose endpoint saves every put, and what it sent of puts and tells.
  async function savingFrame() {
    const scope = scopeEndpoint({puts: false})
    const saving = (message) => (message.type === "put" ? [{v: 1, type: "saved", call: message.call, revision: 1}] : scope(message))
    const {api, handshake, sockets} = await frameClient({streams: saving})
    handshake()
    await api.stream("frame.state", null, () => {})
    await api.stream("frame.told", null, () => {})
    return {api, sent: () => sockets[0].sent.filter(({type}) => type === "put" || type === "tell")}
  }

  test("a value that serializes as null without being null is refused: only a literal null removes a key", async () => {
    const {api, sent} = await savingFrame()
    const nulled = Object.defineProperty({score: 7}, "toJSON", {value: () => null})
    await assert.rejects(api.put("total", nulled, {base: 7}), {code: "invalid_argument"})
    await assert.rejects(api.tell(nulled), {code: "invalid_argument"})
    assert.deepEqual(sent(), [])
  })

  test("a value the page changes after the call is sent as it stood at the call", async () => {
    const {api, sent} = await savingFrame()
    const kept = {score: 7}
    const putting = api.put("total", kept, {base: 7})
    const telling = api.tell(kept)
    kept.score = NaN
    await Promise.all([putting, telling])
    assert.deepEqual(
      sent().map(({type, value}) => [type, value]),
      [
        ["put", {score: 7}],
        ["tell", {score: 7}]
      ]
    )
  })

  test("a lone surrogate, which the endpoint cannot read, is refused and nothing is sent", async () => {
    const {api, sent} = await savingFrame()
    for (const value of [String.fromCharCode(0xd800), `fine${String.fromCharCode(0xdfff)}`, {[String.fromCharCode(0xdfff)]: "fine"}]) {
      await assert.rejects(api.put("total", value, {base: 7}), {code: "invalid_argument"}, JSON.stringify(value))
      await assert.rejects(api.tell(value), {code: "invalid_argument"}, JSON.stringify(value))
    }
    assert.deepEqual(sent(), [])
    // The positive control: a pair of surrogates, and text that only spells an escape, are sent.
    await api.put("total", "🪴 \\ud800", {base: 7})
    assert.deepEqual(sent().at(-1).value, "🪴 \\ud800")
  })

  test("a key or a value past the wire's bounds is refused in the page with the socket's reason, and nothing is sent", async () => {
    // An endpoint that saves every put it is sent.
    const scope = scopeEndpoint({puts: false})
    const saving = (message) => (message.type === "put" ? [{v: 1, type: "saved", call: message.call, revision: 1}] : scope(message))
    const {api, handshake, sockets} = await frameClient({streams: saving})
    handshake()
    await api.stream("frame.state", null, () => {})
    await api.stream("frame.told", null, () => {})
    const sent = () => sockets[0].sent.filter(({type}) => type === "put" || type === "tell")

    // A key is 1 to 128 bytes of [A-Za-z0-9_.:/-].
    for (const key of ["", "k".repeat(129), "a key", "clé", "draft\n"]) {
      assert.deepEqual({...(await api.put(key, 1, {base: 0}))}, {outcome: "refused", reason: "invalid_argument"}, JSON.stringify(key))
    }
    // A value is at most 3,072 bytes of compact JSON, counted in bytes.
    for (const value of ["x".repeat(3071), "é".repeat(1536), {text: "x".repeat(3062)}]) {
      assert.deepEqual({...(await api.put("draft", value, {base: 0}))}, {outcome: "refused", reason: "too_big"}, JSON.stringify(value).length)
      await assert.rejects(api.tell(value), {code: "too_big"})
    }
    assert.deepEqual(sent(), [])

    // The positive control: at the bounds, each is sent.
    const key = "a.Z_0:/-".padEnd(128, "k")
    await api.put(key, "x".repeat(3070), {base: 0})
    await api.put("draft", "é".repeat(1535), {base: 0})
    await api.tell("x".repeat(3070))
    await eventually(() => sent().length === 3)
    assert.deepEqual(
      sent().map(({type, key, value}) => [type, key, new TextEncoder().encode(JSON.stringify(value)).length]),
      [
        ["put", key, 3072],
        ["put", "draft", 3072],
        ["tell", undefined, 3072]
      ]
    )
  })

  test("a put whose connection is lost before its answer answers unknown and is never sent again", async () => {
    const {api, handshake, sockets} = await frameClient({streams: scopeEndpoint({state: STATE_PICTURE, puts: false})})
    handshake()
    const handle = await api.stream("frame.state", null, () => {})

    const put = api.put(PUT_FIRST.key, PUT_FIRST.value, {base: PUT_FIRST.base})
    await eventually(() => sockets[0].sent.some(({type}) => type === "put"))
    sockets[0].drop()
    assert.deepEqual({...(await put)}, {outcome: "unknown"})

    // The stream opens again on a new connection, and the put is not on it.
    await eventually(() => handle.state === "live" && sockets.length === 2, {tries: 40, stepMs: 50})
    assert.deepEqual(
      sockets.flatMap((socket) => socket.sent).filter(({type}) => type === "put"),
      [PUT_FIRST]
    )
    handle.close()
  })

  test("an answer naming a put this connection never issued, or an outcome no put answers with, settles nothing and throws nothing", async () => {
    const {api, handshake, sockets} = await frameClient({streams: scopeEndpoint({puts: false})})
    handshake()
    await api.stream("frame.state", null, () => {})

    let settled = null
    api.put(PUT_FIRST.key, PUT_FIRST.value, {base: PUT_FIRST.base}).then((answer) => (settled = answer))
    await eventually(() => sockets[0].sent.some(({type}) => type === "put"))
    const {call} = sockets[0].sent.find(({type}) => type === "put")

    const names = ["constructor", "__proto__", "toString", "hasOwnProperty", "valueOf"]
    const answers = [
      {v: 1, type: "saved", call: call + 1, revision: 1},
      {v: 1, type: "refused", call: call + 1, reason: "forbidden"},
      ...names.map((name) => ({v: 1, type: "saved", call: name, revision: 1})),
      ...names.map((name) => ({v: 1, type: name, call, revision: 1})),
      ...names.map((name) => ({v: 1, type: name, sub: 1})),
      {v: 1, type: "unknown", call},
      `{"v":1,"type":"saved","call":${call},"revision":1,"__proto__":{"revision":2}}`
    ]
    for (const answer of answers) {
      assert.doesNotThrow(() => sockets[0].say(answer), JSON.stringify(answer))
    }

    // The positive control: its own answer, by its call, settles it. A put
    // settles once, so had any answer above settled it, this one would not.
    sockets[0].say({v: 1, type: "saved", call, revision: 7})
    await eventually(() => settled !== null)
    assert.deepEqual({...settled}, {outcome: "saved", revision: 7})
  })

  test("a page that is no frame keeps and tells nothing", async () => {
    const {api} = await frameClient({framed: false})
    await assert.rejects(api.put("draft", 1, {base: 0}), {code: "no_frame"})
    await assert.rejects(api.tell(1), {code: "no_frame"})
  })

  for (const [where, client] of Object.entries(scopeFrames)) {
    test(`on ${where}, frame.state hears its picture with its revision, and drops an item at or below it or at or below the key's last`, async () => {
      const later = [
        // At or below the picture's revision: of a key it holds, and of one it lacks.
        stateEvent("set", "budget", PICTURE_REVISION - 2),
        stateEvent("set", "fresh", PICTURE_REVISION),
        // Past it, but at or below the key's last.
        stateEvent("set", "draft", STATE_PICTURE[3].revision + 1),
        // Past both.
        stateEvent("set", "fresh", PICTURE_REVISION + 10)
      ]
      const {api} = await client(scopeEndpoint({state: [...stateOf(1), ...later]}))
      const heard = []
      await api.stream("frame.state", null, (event) => heard.push(event))

      const changes = stateOf(1).filter(({type}) => type === "event")
      const expected = [
        stateItem(changes[0]),
        stateItem(changes[1]),
        // The page is handed the picture's revision: how fresh its picture is.
        {id: null, event: "snapshot", data: null, revision: PICTURE_REVISION, at: STATE_PICTURE[3].at},
        stateItem(changes[2]),
        stateItem(changes[3]),
        stateItem(later[3])
      ]
      await eventually(() => heard.length === expected.length)
      await tick()
      assert.deepEqual(heard, expected)
    })

    test(`on ${where}, an empty picture's snapshot hands the page its revision`, async () => {
      // Subscription 3's scope had its last key removed: no item, and the head's revision.
      const [, snapshot] = stateOf(3)
      const {api} = await client(scopeEndpoint({state: stateOf(3)}))
      const heard = []
      await api.stream("frame.state", null, (event) => heard.push(event))
      await eventually(() => heard.length === 1)
      assert.deepEqual(heard, [{id: null, event: "snapshot", data: null, revision: snapshot.revision, at: snapshot.at}])
    })

    test(`on ${where}, frame.state opens again after a lost connection, its fresh picture without a key removed meanwhile`, async () => {
      // The second picture: `budget` was removed meanwhile, and `draft` moved on.
      const [, draft, budget, snapshot] = STATE_PICTURE
      const again = [{...draft, data: {...draft.data, revision: 18}}, {...snapshot, revision: 19}]
      let opens = 0
      const pictures = (message) => {
        if (message.type !== "subscribe") return []
        opens += 1
        return [{v: 1, type: "subscribed", sub: message.sub}, ...(opens === 1 ? [draft, budget, snapshot] : again)].map((reply) => ({
          ...reply,
          sub: message.sub
        }))
      }
      const {api, sockets} = await client(pictures)

      const keys = new Map()
      const events = []
      const handle = await api.stream("frame.state", null, (event) => {
        events.push(event.event)
        if (event.event === "resync") keys.clear()
        if (event.event === "frame.state" && event.data.kind === "set") keys.set(event.data.key, event.data.value)
        if (event.event === "frame.state" && event.data.kind === "removed") keys.delete(event.data.key)
      })
      await eventually(() => events.length === 3)
      assert.deepEqual([...keys.keys()].sort(), ["budget", "draft"])
      sockets[sockets.length - 1].drop()

      assert.equal(handle.state, "unavailable")
      await eventually(() => events.length === 7, {tries: 40, stepMs: 50})
      assert.deepEqual(events, ["frame.state", "frame.state", "snapshot", "unavailable", "resync", "frame.state", "snapshot"])
      assert.deepEqual([...keys.keys()], ["draft"])
      assert.equal(handle.state, "live")
      handle.close()
    })

    test(`on ${where}, tell sends its value and frame.told's items are heard as told`, async () => {
      const {api, sockets} = await client(scopeEndpoint())
      const heard = []
      await api.stream("frame.told", null, (event) => heard.push(event))
      await api.tell(TELL.value)
      await eventually(() => sockets[0].sent.some(({type}) => type === "tell") && heard.length === 2)

      assert.deepEqual(
        sockets[0].sent.filter(({type}) => type === "tell"),
        [TELL]
      )
      const [, , {data}] = stateOf(2)
      assert.deepEqual(heard, [
        {id: null, event: "snapshot", data: null, revision: null, at: stateOf(2)[1].at},
        {id: null, event: "told", data: {value: data.value, from: data.from, at: data.at}, revision: null, at: data.at}
      ])
      await assert.rejects(api.tell(undefined), {code: "invalid_argument"})
    })
  }
})

describe("a canvas's change names the base the page gave", () => {
  const CHANGE = {card: "msg_0190f3a2-7b1c-7d2e-8f3a-1b2c3d4e5f63", act: "change", set: {title: "Ship the beta"}, base: 6}

  test("a change is sent with its base, and a stale answer carries the card's revision", async () => {
    const client = await canvasClient()
    const port = client.open(SHOWN)
    const {api, heard} = client

    const answer = api.card([CHANGE])
    await eventually(() => heard.some((message) => message.verb === "card"))
    const {args} = heard.find((message) => message.verb === "card")
    assert.deepEqual(args.acts, [CHANGE])

    port.postMessage(toFrameMessage("card", CANVAS, {call: args.call, outcome: "refused", reason: "stale", at: 0, revision: 9}))
    assert.deepEqual({...(await answer)}, {outcome: "refused", reason: "stale", at: 0, revision: 9})
  })

  test("a change with no base is refused before anything is sent: the SDK never fills it in", async () => {
    const client = await canvasClient()
    client.open(SHOWN)
    const {api, heard} = client
    const {base: _base, ...baseless} = CHANGE

    await assert.rejects(api.card([baseless]), {code: "invalid_argument"})
    await settled(client)
    assert.deepEqual(
      heard.filter((message) => message.verb === "card"),
      []
    )
  })
})
