// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The shipped canvas (seed/entries/local/t/canvas): its model, everything
// the page does apart from drawing, run here as the page runs it (Node
// strips its types), against a stand-in for window.cyfr; and what its
// sources hold.

import assert from "node:assert/strict"
import {readFileSync, readdirSync} from "node:fs"
import {describe, mock, test} from "node:test"

import {endsClear} from "./foot.mjs"
import {createClient} from "../../js/sdk/client.js"
import {CREDENTIAL, HANDSHAKE, toFrameMessage} from "../../js/sdk/wire.js"
import {eventually, fixture, stubSockets} from "../sdk/support.mjs"

import {
  CARDS,
  CARD_ITEMS,
  EMPTY,
  KIND_WORDS,
  MAX_RUNS,
  MAX_SCHEDULE_RUNS,
  RETRY_MS,
  SAID_MS,
  STALE,
  LINK_GONE,
  LINK_NOT_OPENED,
  STREAMS,
  WIDGETS,
  BLANK,
  EMPTY_ANSWER,
  TOO_LONG,
  WORDS_MAX,
  answerAct,
  answerCard,
  answeredWithError,
  emptyWords,
  choosesAtOnce,
  chooseCard,
  askAqua,
  boundWords,
  draftOf,
  keepDraft,
  atWork,
  attentionColumn,
  board,
  bound,
  byNextFire,
  canvas,
  causes,
  covered,
  delivered,
  deliveryNote,
  dismissCard,
  entryName,
  entryRef,
  finishedCount,
  fold,
  hidden,
  nothingYet,
  isShown,
  openEdit,
  openLink,
  editAct,
  pick,
  prose,
  saveEdit,
  parseRef,
  postured,
  recentRows,
  relative,
  resynced,
  sayer,
  scheduleRows,
  shortReason,
  showFile,
  showRun,
  showThread,
  showWidget,
  snapshotted,
  start,
  starter,
  strip,
  text,
  today,
  told,
  week
} from "../../../../../seed/entries/local/t/canvas/0.15.6/src/model.ts"
import * as canvasModel from "../../../../../seed/entries/local/t/canvas/0.15.6/src/model.ts"

const VERSION = new URL("../../../../../seed/entries/local/t/canvas/0.15.6/", import.meta.url)
const SCAFFOLD = new URL("../../../lib/compendium/scaffold.ex", import.meta.url)

const manifest = () => JSON.parse(readFileSync(new URL("cyfr-manifest.json", VERSION), "utf8"))
const page = () => readFileSync(new URL("src/Canvas.tsx", VERSION), "utf8")
const model = () => readFileSync(new URL("src/model.ts", VERSION), "utf8")
// One component of the page's source: from its `function` to the next top-level one.
const component = (name) => {
  const source = page()
  const from = source.indexOf(`\nfunction ${name}(`)
  assert.ok(from >= 0, name)
  const to = source.indexOf("\nfunction ", from + 1)
  return source.slice(from, to < 0 ? undefined : to)
}
const sources = () => files(new URL("src/", VERSION)).map((file) => readFileSync(file, "utf8"))

// Every pending reaction runs: a promise's handlers, then theirs.
const settle = () => new Promise((resolve) => setImmediate(resolve))

// window.cyfr as the canvas uses it. Each stream open waits for the test
// to open it (`accept`) or refuse it (`refuse`), and an open stream ends
// when the test ends it (`end`); `send` tells the page a change of the
// stream, as the SDK names it, by the stream's own name. A write of the
// preferences or a card's act is answered with the next of `answers`' for it.
function sdk(thread = null) {
  const opens = []
  const calls = {
    ready: 0,
    open: [],
    prefs: [],
    settings: [],
    card: [],
    show: [],
    covered: null,
    posture: null,
    canvas: null
  }
  const answers = {prefs: [], card: []}
  const cyfr = {
    canvas: null,
    thread,
    on(event, handler) {
      assert.ok(["covered", "posture", "canvas"].includes(event), event)
      calls[event] = handler
      return () => {
        calls[event] = null
      }
    },
    stream(name, subject, onEvent) {
      return new Promise((resolve, reject) => {
        const open = {name, subject, closedByPage: false}
        open.send = (data) => onEvent({id: null, event: name, data, revision: null})
        open.refuse = (error) => reject(error)
        open.accept = () => {
          let end
          const closed = new Promise((r) => (end = r))
          open.end = end
          resolve({
            closed,
            close() {
              open.closedByPage = true
              end()
            }
          })
        }
        opens.push(open)
      })
    },
    open(ref) {
      calls.open.push(ref)
    },
    settings(name, ref = null) {
      calls.settings.push([name, ref])
    },
    prefs(document) {
      calls.prefs.push(document)
      return Promise.resolve(answers.prefs.shift())
    },
    card(acts) {
      calls.card.push(acts)
      return Promise.resolve(answers.card.shift())
    },
    show(file) {
      calls.show.push(file)
    },
    ready() {
      calls.ready += 1
    }
  }
  const latest = (name) => opens.filter((open) => open.name === name).at(-1)
  return {cyfr, opens, calls, answers, latest}
}

function started(thread = null) {
  const shell = sdk(thread)
  const states = []
  const stop = start(shell.cyfr, (state) => states.push(state))
  return {...shell, stop, state: () => states.at(-1) ?? EMPTY}
}

// window.cyfr as the model's taps meet it: each call kept, and each answer
// the next of its queue.
function shell() {
  const calls = {open: [], settings: [], prefs: [], card: [], show: [], openLink: []}
  const answers = {open: [], prefs: [], card: [], openLink: []}
  const cyfr = {
    // cyfr.links's answer, each link with its place (the SDK's own tests
    // hold its grammar); the model reads it only as prose's argument.
    links: () => [],
    openLink(card, revision, url) {
      calls.openLink.push([card, revision, url])
      return Promise.resolve(answers.openLink.shift() ?? {outcome: "opened"})
    },
    card(acts) {
      calls.card.push(acts)
      return Promise.resolve(answers.card.shift())
    },
    show(file) {
      calls.show.push(file)
    },
    open(ref) {
      calls.open.push(ref)
      return Promise.resolve(answers.open.shift())
    },
    settings(name, ref = null) {
      calls.settings.push([name, ref])
    },
    prefs(document) {
      calls.prefs.push(document)
      return Promise.resolve(answers.prefs.shift())
    }
  }
  return {cyfr, calls, answers}
}

// window.cyfr whose stream handles the test ends and marks, as the SDK
// does: each stream opens at once, each open counted by name, and the test
// tells its handler what the SDK would, by event name.
function contract() {
  const handlers = new Map()
  const counts = new Map()
  const handles = new Map()
  const states = []
  const cyfr = {
    canvas: null,
    on: () => () => {},
    ready() {},
    stream(name, _subject, onEvent) {
      handlers.set(name, onEvent)
      counts.set(name, (counts.get(name) || 0) + 1)
      let end
      const handle = {state: "live", close() {}, closed: new Promise((resolve) => (end = resolve))}
      handles.set(name, {handle, end})
      return Promise.resolve(handle)
    }
  }
  const stop = start(cyfr, (state) => states.push(state))
  const tell = (name, event, data = null, revision = null, at = "2026-11-10T14:20:00Z") =>
    handlers.get(name)({id: null, event, data, revision, at})
  return {stop, counts, handles, tell, state: () => states.at(-1) ?? EMPTY}
}

// What the SDK rejects a stream open with for `answer`, one of
// tests/fixtures/tincture_wire.json's stream_rejections: its own
// rejection, as the page meets it. No answer is a connection that closes
// before it opens.
async function rejection(answer) {
  const win = {location: {pathname: "/"}, parent: {}}
  const endpoint = stubSockets({answer: () => [answer], opens: answer !== null})
  const {api, onWindowMessage} = createClient({win, socketFn: endpoint.socketFn, base: "https://cyfr.test/"})
  const channel = new MessageChannel()
  onWindowMessage({source: win.parent, data: {v: 1, type: HANDSHAKE, frame: "frm_shipped_canvas"}, ports: [channel.port2]})
  channel.port1.postMessage({v: 1, type: CREDENTIAL, frame: "frm_shipped_canvas", credential: "frm.v2.shipped"})
  try {
    const opened = api.stream("runs.changes", null, () => {})
    if (answer === null) {
      await eventually(() => endpoint.sockets.length === 1)
      endpoint.sockets[0].drop()
    }
    await opened
  } catch (error) {
    return error
  } finally {
    channel.port1.close()
  }
  assert.fail(`the SDK opened a stream on ${JSON.stringify(answer)}`)
}

const run = (execution_id, kind, extra = {}) => ({kind, execution_id, reference: `r:local.${execution_id}:1.0.0`, ...extra})

// Each item a change of `stream`, at a revision above the one before.
const foldAll = (stream, items, state = EMPTY) => items.reduce((held, item, i) => fold(held, stream, item, i + 1), state)
const folded = (...items) => foldAll("runs.changes", items)

// The wire's failed run (tests/fixtures/tincture_wire.json, stream_events
// runs.changes, exec_vector_failed), as each failed run here is built from
// it, without who started it or whether a retry runs it, which each test
// says.
const failed = (id, extra = {}) => {
  const wire = fixture.stream_events["runs.changes"].map(({event}) => event).find((e) => e.kind === "failed")
  const {origin: _origin, retryable: _retryable, revision: _revision, at: _at, ...change} = wire
  return {...change, execution_id: id, ...extra}
}
const failedFor = (id, reference, cls, cause) => failed(id, {reference, error: {class: cls, cause}})

// The stream's vector (tests/fixtures/cards_stream.json): a workspace
// thread's binding and the daily one, each its subject and its picture.
const vector = JSON.parse(readFileSync(new URL("../../../../../tests/fixtures/cards_stream.json", import.meta.url), "utf8"))
const {workspace, daily} = vector.bindings

// The thread the SDK tells a canvas bound to a binding's subject.
const threadOf = (binding) =>
  binding.subject === "daily"
    ? {kind: "daily", id: "daily", title: "Today"}
    : {kind: "workspace", id: binding.subject, title: "Move the blog"}

// A binding's picture heard whole, as after an open: each item at its own
// revision, then its snapshot.
// A time as the canvas shows one in UTC on a day that is today: the hour
// and minute in the person's locale.
const clockOf = (iso) => new Date(iso).toLocaleTimeString(undefined, {hour: "2-digit", minute: "2-digit", timeZone: "UTC"})
// A state whose person is in `zone`, as the canvas's open tells it.
const zoned = (zone, state = EMPTY) => canvas(state, {prefs: {document: {}, revision: 1}, appearance: {time_zone: zone}})
const pictured = (binding, picture = binding.picture, state = bound(EMPTY, threadOf(binding))) =>
  snapshotted(
    picture.reduce((held, item) => fold(held, CARDS, item, item.revision), resynced(state, CARDS)),
    CARDS
  )

// Every card the board draws, those inside another among them.
const drawn = (view) => {
  const all = (cards) => cards.flatMap((card) => [card, ...all(card.inside)])
  return all([...view.open, ...view.closed])
}
const titled = (view, title) => drawn(view).find((card) => card.title === title)

describe("an entry's reference", () => {
  test("reads r: a reagent and t: a tincture, the publisher split from the name at the last dot", () => {
    assert.deepEqual(parseRef("r:local.x:1.0.0"), {kind: "r", publisher: "local", name: "x", version: "1.0.0"})
    assert.deepEqual(parseRef("t:local.x"), {kind: "t", publisher: "local", name: "x", version: null})
    assert.deepEqual(parseRef("r:stripe.com.payments:2.0.0-rc.1"), {
      kind: "r",
      publisher: "stripe.com",
      name: "payments",
      version: "2.0.0-rc.1"
    })
    assert.equal(entryRef("r:local.openai:2.0.0"), "r:local.openai")
    assert.equal(entryRef("t:local.x"), "t:local.x")
    assert.equal(entryName("r:local.openai:2.0.0"), "openai")
    assert.deepEqual(KIND_WORDS, {r: "reagent", t: "tincture"})
  })

  test("refuses every other form: an old kind, a long one, s:, an upper-case kind and no kind", () => {
    const refused = [
      "reagent:local.x",
      "x:local.x:1.0.0",
      "tincture:local.x:1.0.0",
      "reagent:local.x:1.0.0",
      "tincture:local.x",
      "c:local.x",
      "f:local.x",
      "s:local.x",
      "R:local.x",
      "local.x:1.0.0",
      "local.x",
      "r:x",
      ""
    ]
    for (const reference of refused) {
      assert.equal(parseRef(reference), null, reference)
      assert.equal(entryRef(reference), null, reference)
      assert.equal(entryName(reference), "", reference)
    }
  })

  test("a run's row names its entry and says its kind and version; one it cannot read is shown as its text", () => {
    const {rows} = recentRows(
      folded(
        run("a", "completed", {reference: "r:local.weather:1.2.0"}),
        run("b", "completed", {reference: "t:alice.dash:0.1.0"}),
        run("c", "completed", {reference: "c:local.openai:1.4.3"})
      ),
      8
    )
    assert.deepEqual(
      rows.map(({name, detail}) => [name, detail]),
      [
        ["c:local.openai:1.4.3", ""],
        ["dash", "tincture · 0.1.0"],
        ["weather", "reagent · 1.2.0"]
      ]
    )
  })

  test("a failure whose reference it cannot read is stated with its text", () => {
    const state = folded(
      failedFor("a", "r:local.openai:2.0.0", "setup_required", "needs_setup"),
      failedFor("b", "c:local.claude:1.4.3", "setup_required", "needs_setup")
    )
    const [cause] = causes(state)
    assert.deepEqual(cause.entries, [
      {ref: null, name: "c:local.claude:1.4.3", count: 1},
      {ref: "r:local.openai", name: "openai", count: 1}
    ])
  })
})

describe("the runs", () => {
  test("an agent's run, Aqua's turn, is neither listed nor counted: the runs are the reagents'", () => {
    const state = folded(
      run("weather", "completed"),
      failed("nudge", {reference: "agent:local.aqua", origin: "schedule", error: {class: "internal", cause: "failed"}})
    )
    assert.deepEqual(state.runs.map((r) => r.execution_id), ["weather"])
    assert.deepEqual(recentRows(state, 8).rows.map((row) => row.name), ["weather"])
    assert.deepEqual(causes(state), [])
    assert.equal(today(state).sentence, "Your last run finished.")
  })

  test("the week's today and a scheduled run's day are one calendar day, the person's", () => {
    // The shell says Kiritimati, where 10:05Z is 00:05 on Sunday the 6th; a run at 11:00Z is that day too.
    const now = new Date("2026-12-05T10:05:00Z")
    const state = fold(zoned("Pacific/Kiritimati"), "schedules.changes", {kind: "changed", schedule_id: "s1", name: "Morning", status: "active", next_run_at: "2026-12-05T11:00:00Z", last_run_at: "2026-10-31T12:30:00Z"}, 1)
    const sunday = new Date("2026-12-06T12:00:00Z")
    const [first] = week(state, now)
    assert.deepEqual(
      [first.today, first.day, first.label, first.next],
      [true, 6, sunday.toLocaleDateString(undefined, {weekday: "short", timeZone: "UTC"}), ["Morning"]]
    )
    // A run long past is named by its date there: the 31st of October at 12:30Z is the 1st of November.
    assert.equal(scheduleRows(state, now)[0].last, new Date("2026-11-01T12:00:00Z").toLocaleDateString(undefined, {day: "numeric", month: "short", timeZone: "UTC"}))
  })
})

describe("ready()", () => {
  test("is called once, after every stream's open has settled, a refused one among them", async () => {
    const page = started()
    await settle()
    assert.deepEqual(page.opens.map((open) => [open.name, open.subject]), STREAMS.map((name) => [name, null]))
    assert.deepEqual(STREAMS, ["runs.changes", "schedules.changes", "schedule_runs.changes", "cards.changes"])

    page.latest("runs.changes").accept()
    page.latest("schedules.changes").refuse(new Error("schedules.changes is not a stream this canvas may read."))
    page.latest("schedule_runs.changes").accept()
    await settle()
    assert.equal(page.calls.ready, 0, "ready before the last open settled")

    page.latest(CARDS).accept()
    await settle()
    assert.equal(page.calls.ready, 1)
    assert.deepEqual(page.state().refusals, {"schedules.changes": "schedules.changes is not a stream this canvas may read."})

    page.latest("runs.changes").send(run("a", "started"))
    await settle()
    assert.equal(page.calls.ready, 1)
    page.stop()
  })

  test("is called when every open is refused, and a refusal with no sentence gets one", async () => {
    const page = started()
    await settle()
    page.latest("runs.changes").refuse(new Error(""))
    page.latest("schedules.changes").refuse("not an error")
    page.latest("schedule_runs.changes").refuse(new Error("Refused."))
    page.latest(CARDS).refuse(new Error("Refused."))
    await settle()
    assert.equal(page.calls.ready, 1)
    assert.deepEqual(page.state().refusals, {
      "runs.changes": "This stream could not be opened.",
      "schedules.changes": "This stream could not be opened.",
      "schedule_runs.changes": "Refused.",
      [CARDS]: "Refused."
    })
    page.stop()
  })

  test("is not called once the page stopped before its streams settled", async () => {
    const page = started()
    await settle()
    page.stop()
    for (const open of page.opens) open.accept()
    await settle()
    assert.equal(page.calls.ready, 0)
    assert.ok(page.opens.every((open) => open.closedByPage), "a stream opened after the stop stayed open")
  })
})

describe("a stream's first open", () => {
  test("one the endpoint could not be reached for is opened again on the retry pauses, and the page is ready meanwhile", async (t) => {
    const unreachable = await rejection(null)
    t.mock.timers.enable({apis: ["setTimeout"]})
    const page = started()
    await settle()

    for (const open of page.opens) open.refuse(unreachable)
    await settle()
    assert.equal(page.calls.ready, 1)
    assert.deepEqual(page.state().refusals, {})
    assert.equal(page.opens.length, STREAMS.length)

    // Opened again after the first pause, and after the next one when that
    // open fails too.
    t.mock.timers.tick(RETRY_MS[0] - 1)
    await settle()
    assert.equal(page.opens.length, STREAMS.length, "opened again before its pause")
    t.mock.timers.tick(1)
    await settle()
    assert.equal(page.opens.length, 2 * STREAMS.length, "no retry was scheduled after the first open's network failure")

    for (const open of page.opens.slice(STREAMS.length)) open.refuse(unreachable)
    await settle()
    t.mock.timers.tick(RETRY_MS[1])
    await settle()
    assert.equal(page.opens.length, 3 * STREAMS.length)

    // The server is back: each stream opens and delivers.
    for (const open of page.opens.slice(2 * STREAMS.length)) open.accept()
    page.latest("runs.changes").send(run("a", "failed"))
    await settle()
    assert.deepEqual(page.state().runs.map((r) => r.execution_id), ["a"])
    assert.deepEqual(page.state().refusals, {})
    assert.equal(page.calls.ready, 1)
    page.stop()
  })

  test("each SDK rejection the wire vectors list is tried again when unanswered and final when refused", async (t) => {
    const cases = []
    for (const vector of fixture.stream_rejections.cases) cases.push({...vector, error: await rejection(vector.answer)})
    assert.ok(cases.some(({rejects}) => rejects.class === "unavailable"))
    assert.ok(cases.some(({rejects}) => rejects.class !== "unavailable"))

    t.mock.timers.enable({apis: ["setTimeout"]})
    for (const {answer, rejects, error} of cases) {
      const label = JSON.stringify(answer)
      assert.equal(error.code, rejects.class, label)
      const page = started()
      await settle()
      for (const open of page.opens) open.refuse(error)
      await settle()
      assert.equal(page.calls.ready, 1, label)

      if (rejects.class === "unavailable") {
        assert.deepEqual(page.state().refusals, {}, label)
        t.mock.timers.tick(RETRY_MS[0])
        await settle()
        assert.equal(page.opens.length, 2 * STREAMS.length, label)
      } else {
        assert.deepEqual(page.state().refusals, Object.fromEntries(STREAMS.map((name) => [name, rejects.message])), label)
        t.mock.timers.tick(RETRY_MS.at(-1))
        await settle()
        assert.equal(page.opens.length, STREAMS.length, `${label} was opened again`)
      }
      page.stop()
    }
  })

  test("a refusal met on a retry of an unanswered first open is final and shown", async (t) => {
    const unreachable = await rejection(null)
    const refusal = await rejection(fixture.stream_rejections.cases.find(({rejects}) => rejects.class === "forbidden").answer)
    t.mock.timers.enable({apis: ["setTimeout"]})
    const page = started()
    await settle()

    for (const open of page.opens) open.refuse(unreachable)
    await settle()
    t.mock.timers.tick(RETRY_MS[0])
    await settle()
    for (const open of page.opens.slice(STREAMS.length)) open.refuse(refusal)
    await settle()

    assert.deepEqual(page.state().refusals, Object.fromEntries(STREAMS.map((name) => [name, refusal.message])))
    t.mock.timers.tick(RETRY_MS.at(-1))
    await settle()
    assert.equal(page.opens.length, 2 * STREAMS.length)
    page.stop()
  })
})

describe("a tap's answer", () => {
  test("a tap's answer is said for its moment from the last answer, the same words again included", (t) => {
    t.mock.timers.enable({apis: ["setTimeout"]})
    const shown = []
    const {say} = sayer((said) => shown.push(said))
    assert.equal(SAID_MS, 4_000)

    // A tap dropped, and the next dropped the same way three seconds on:
    // the words stay for the whole moment after the second.
    say("Not opened: tap again")
    t.mock.timers.tick(3_000)
    say("Not opened: tap again")
    t.mock.timers.tick(SAID_MS - 1)
    assert.deepEqual(shown, ["Not opened: tap again", "Not opened: tap again"])
    t.mock.timers.tick(1)
    assert.deepEqual(shown, ["Not opened: tap again", "Not opened: tap again", null])

    // Other words in the moment replace them and start their own; null
    // clears them at once, and nothing later clears anything again.
    say("Tap again in a moment")
    t.mock.timers.tick(1_000)
    say("No answer yet")
    t.mock.timers.tick(SAID_MS - 1)
    assert.equal(shown.at(-1), "No answer yet")
    say(null)
    t.mock.timers.tick(SAID_MS * 2)
    assert.deepEqual(shown.slice(3), ["Tap again in a moment", "No answer yet", null])

    // Every tap's answer on the page is said through it: a card's and a
    // card's link's.
    assert.match(page(), /const \[\{ say, stop \}\] = useState\(\(\) => sayer<T>\(setSaid\)\);/)
    assert.match(page(), /useEffect\(\(\) => stop, \[stop\]\);/)
    assert.equal([...page().matchAll(/= useSaid(?:<Missed>)?\(\)/g)].length, 2)
    assert.doesNotMatch(page(), /setTimeout/)
  })
})

describe("what the shell tells the canvas", () => {
  test("covered keeps the rects that are rects, and a posture only desk or hand", async () => {
    const page = started()
    const rect = {x: 10, y: 20, width: 300, height: 200}
    page.calls.covered([rect, {x: 1}, null, {x: 0, y: 0, width: NaN, height: 1}])
    assert.deepEqual(page.state().covered, [rect])
    page.calls.covered("nothing")
    assert.deepEqual(page.state().covered, [])
    page.calls.posture("hand")
    assert.equal(page.state().posture, "hand")
    page.calls.posture("lap")
    assert.equal(page.state().posture, "hand")
    assert.deepEqual(covered(EMPTY, [rect]).covered, [rect])
    assert.equal(postured(EMPTY, "desk").posture, "desk")
    page.stop()
  })
})

describe("runs.changes", () => {
  test("keeps the latest kind of each run, newest first", () => {
    const state = folded(
      run("a", "completed", {duration_ms: 12}),
      run("b", "failed", {error: {class: "internal", cause: "failed"}}),
      run("c", "started"),
      run("c", "completed"),
      run("d", "started")
    )
    assert.deepEqual(state.runs.map((r) => [r.execution_id, r.kind]), [["d", "started"], ["c", "completed"], ["b", "failed"], ["a", "completed"]])
  })

  test("folds the wire's run events, a running run and an ended one, whole", () => {
    const events = fixture.stream_events["runs.changes"].map(({event}) => event)
    assert.equal(events.length, 2)
    const state = folded(...events)
    assert.deepEqual(state.runs, [...events].reverse())
    assert.equal(state.runs.find((r) => r.kind === "started").ended_at, null)
    assert.ok(state.runs.every((r) => typeof r.started_at === "string"))
  })

  test("a start that arrives after the run finished leaves its outcome", () => {
    const state = folded(run("a", "failed"), run("a", "started"))
    assert.deepEqual(state.runs.map((r) => r.kind), ["failed"])
  })

  test("holds the newest runs alone, and nothing that names no run", () => {
    const items = Array.from({length: MAX_RUNS + 5}, (_, i) => run(`r${i}`, "completed"))
    const state = folded(...items, {kind: "completed"}, {kind: "failed", execution_id: 7})
    assert.equal(state.runs.length, MAX_RUNS)
    assert.equal(state.runs[0].execution_id, `r${MAX_RUNS + 4}`)
    assert.equal(state.runs.at(-1).execution_id, "r5")
  })
})

describe("schedules.changes", () => {
  test("keeps each schedule by id, sorted by its next fire, and drops a removed one", () => {
    const schedule = (id, next, extra = {}) => ({kind: "changed", schedule_id: id, name: `Schedule ${id}`, next_run_at: next, ...extra})
    const state = foldAll("schedules.changes", [
      schedule("s1", "2026-10-28T10:00:00Z"),
      schedule("s2", "2026-10-27T12:00:00Z"),
      schedule("s3", null, {status: "paused"}),
      schedule("s4", "2026-10-27T09:00:00Z"),
      schedule("s1", "2026-10-27T13:00:00Z"),
      {kind: "removed", schedule_id: "s4", name: "Schedule s4", next_run_at: "2026-10-27T09:00:00Z"}
    ])
    assert.deepEqual(byNextFire(state).map((s) => [s.schedule_id, s.next_run_at]), [
      ["s2", "2026-10-27T12:00:00Z"],
      ["s1", "2026-10-27T13:00:00Z"],
      ["s3", null]
    ])
  })
})

describe("schedule_runs.changes", () => {
  test("keeps the last runs, newest first, one per occurrence, named by their schedule", () => {
    let state = fold(EMPTY, "schedules.changes", {kind: "changed", schedule_id: "s1", name: "Morning report"}, 1)
    const fired = (occurrence, extra = {}) => ({kind: "fired", schedule_id: "s1", occurrence_id: occurrence, scheduled_for: "2026-10-27T08:00:00Z", ...extra})
    const items = Array.from({length: MAX_SCHEDULE_RUNS + 3}, (_, i) => fired(`o${i}`))
    items.push(fired("o12", {kind: "failed", reason: {class: "timeout", cause: "timed_out"}}))
    state = foldAll("schedule_runs.changes", items, state)
    assert.equal(state.scheduleRuns.length, MAX_SCHEDULE_RUNS)
    assert.deepEqual(state.scheduleRuns.slice(0, 2).map((r) => [r.occurrence_id, r.kind]), [["o12", "failed"], ["o11", "fired"]])
    assert.equal(state.scheduleRuns.at(-1).occurrence_id, "o3")
    // A schedule's row carries the outcome of its last run heard of.
    const [row] = scheduleRows(state, new Date("2026-10-27T09:00:00Z"))
    assert.equal(row.lastOutcome, "bad")
    assert.equal(row.lastFailure, "Last run failed")
    const good = fold(state, "schedule_runs.changes", fired("o14"), 3)
    assert.equal(scheduleRows(good, new Date("2026-10-27T09:00:00Z"))[0].lastFailure, null)
  })

  test("a schedule's last failed fire reads the same on a canvas that heard it live and on one opened after it", () => {
    const now = new Date("2026-10-27T09:00:00Z")
    const schedules = fold(EMPTY, "schedules.changes", {kind: "changed", schedule_id: "s1", name: "Morning report"}, 1)
    const failed = (extra) => ({kind: "failed", schedule_id: "s1", occurrence_id: "o1", scheduled_for: "2026-10-27T08:00:00Z", ...extra})
    // Heard live: the item as the scheduler's failure event carries it.
    const live = (item) => scheduleRows(fold(schedules, "schedule_runs.changes", item, 1), now)[0].lastFailure
    // Opened after it: the item as the stream's refresh reads it from the
    // occurrence, which keeps no reason.
    const opened = (item) => {
      let state = resynced(schedules, "schedule_runs.changes")
      state = fold(state, "schedule_runs.changes", item, null)
      return scheduleRows(snapshotted(state, "schedule_runs.changes"), now)[0].lastFailure
    }
    // A fire refused before its run started: the live event names the run
    // it would have been and a needs-setup cause; the occurrence read back
    // names neither.
    const refusedLive = live(failed({execution_id: "exec_1", reason: {class: "setup_required", cause: "needs_setup"}}))
    const refusedOpened = opened(failed({execution_id: null, reason: null}))
    // A fire whose run started and failed.
    const ranLive = live(failed({execution_id: "exec_2", reason: {class: "timeout", cause: "timed_out"}}))
    const ranOpened = opened(failed({execution_id: "exec_2", reason: null}))
    assert.deepEqual(
      [refusedLive, refusedOpened, ranLive, ranOpened],
      ["Last run failed", "Last run failed", "Last run failed", "Last run failed"]
    )
  })
})

describe("the delivery contract", () => {
  test("a list says it is empty only once its stream's picture has been whole, and a later picture's read keeps that", async () => {
    const p = contract()
    try {
      await settle()
      const lists = ["runs.changes", "schedules.changes", CARDS]
      for (const stream of lists) assert.equal(told(p.state(), stream), false, stream)
      assert.equal(today(p.state()).sentence, "")
      assert.equal(nothingYet(p.state()), false)
      for (const stream of lists) p.tell(stream, "snapshot")
      for (const stream of lists) assert.equal(told(p.state(), stream), true, stream)
      // With no run the day says nothing of runs, told or not.
      assert.equal(today(p.state()).sentence, "")
      assert.equal(nothingYet(p.state()), true)
      p.tell("runs.changes", "resync")
      assert.equal(told(p.state(), "runs.changes"), true)
      // A list denied is no longer told: its section says so, and nothing says it is empty.
      p.tell("runs.changes", "denied", {class: "forbidden", message: "x", stage: "admission"})
      assert.equal(told(p.state(), "runs.changes"), false)
      assert.equal(today(p.state()).sentence, "")
    } finally {
      p.stop()
    }
    // The thread's one empty line waits for its cards' picture
    // (`nothingYet`), and a section with nothing in it is not drawn at all:
    // no count and no sentence says none.
    const thread = component("Thread")
    assert.match(thread, /if \(nothingYet\(state\)\) \{/)
    assert.match(thread, /count=\{known \? `\$\{view\.openCount\} open` : undefined\}/)
    assert.match(thread, /state\.thread\?\.kind === "daily" && view\.threads\.length \+ view\.threadsMore > 0 && \(/)
    assert.match(component("Runs"), /if \(rows\.length === 0 && !refusal && !deliveryNote\(state, \["runs\.changes"\]\)\) return null;/)
    assert.match(component("Schedules"), /if \(rows\.length === 0 && !refusal && !deliveryNote\(state, streams\)\) return null;/)
    assert.doesNotMatch(page(), /className="empty"|none yet|No runs yet|Nothing is scheduled|No workspace threads/)
  })

  test("a delivery event's data is no item: unavailable's time and denied's refusal fold into nothing", async () => {
    const p = contract()
    try {
      await settle()
      p.tell("schedule_runs.changes", "unavailable", {retry_at: "2026-11-10T14:21:00Z"})
      p.tell("schedule_runs.changes", "denied", {class: "forbidden", message: "x", stage: "admission"})
      p.tell("runs.changes", "denied", {class: "forbidden", message: "x", stage: "admission"})
      assert.deepEqual(p.state().scheduleRuns, [])
      assert.deepEqual(p.state().runs, [])
      p.tell("schedule_runs.changes", "schedule_runs.changes", {kind: "fired", schedule_id: "s1", occurrence_id: "o1", execution_id: "ex-1"})
      assert.equal(p.state().scheduleRuns.length, 1)
    } finally {
      p.stop()
    }
  })

  test("a resync replaces the schedule picture, an item gone while hidden included", async () => {
    const p = contract()
    try {
      await settle()
      p.tell("schedules.changes", "schedules.changes", {kind: "changed", schedule_id: "s1", name: "Gone"}, 10)
      p.tell("schedules.changes", "snapshot")
      assert.equal(p.state().schedules.size, 1)
      p.tell("schedules.changes", "resync")
      p.tell("schedules.changes", "snapshot")
      assert.equal(p.state().schedules.size, 0)
    } finally {
      p.stop()
    }
  })

  test("an older change of a schedule after a newer one changes nothing, and a removal stays removed", async () => {
    const p = contract()
    try {
      await settle()
      p.tell("schedules.changes", "schedules.changes", {kind: "changed", schedule_id: "s1", name: "Newer"}, 20)
      p.tell("schedules.changes", "schedules.changes", {kind: "changed", schedule_id: "s1", name: "Older"}, 10)
      assert.equal(p.state().schedules.get("s1").schedule.name, "Newer")
      p.tell("schedules.changes", "schedules.changes", {kind: "removed", schedule_id: "s1"}, 30)
      p.tell("schedules.changes", "schedules.changes", {kind: "changed", schedule_id: "s1", name: "Late"}, 25)
      assert.equal(p.state().schedules.has("s1"), false)
    } finally {
      p.stop()
    }
  })

  test("a denied subscription is not opened again by the page; one the endpoint ended with no refusal is", async () => {
    mock.timers.enable({apis: ["setTimeout"]})
    const p = contract()
    try {
      await settle()
      const denied = p.handles.get("schedules.changes")
      denied.handle.state = "denied"
      p.tell("schedules.changes", "denied", {class: "forbidden", message: "Not covered", stage: "admission"})
      denied.end()
      await settle()
      mock.timers.tick(RETRY_MS[0])
      await settle()
      assert.equal(p.counts.get("schedules.changes"), 1)

      const ended = p.handles.get("runs.changes")
      ended.handle.state = "ended"
      ended.end()
      await settle()
      mock.timers.tick(RETRY_MS[0])
      await settle()
      assert.equal(p.counts.get("runs.changes"), 2)
    } finally {
      p.stop()
      mock.timers.reset()
    }
  })

  test("stale and unavailable are said in the section, the next snapshot clears them, and denied ends it", async () => {
    const p = contract()
    try {
      await settle()
      const runs = ["runs.changes"]
      p.tell("runs.changes", "runs.changes", failed("ex-1"), 5)
      p.tell("runs.changes", "snapshot")
      assert.equal(deliveryNote(p.state(), runs), null)

      p.tell("runs.changes", "stale", null, null, "2026-11-10T14:20:00Z")
      assert.equal(deliveryNote(p.state(), runs).state, "stale")
      assert.match(deliveryNote(p.state(), runs).text, /^As of /)
      assert.equal(p.state().runs.length, 1)

      p.tell("runs.changes", "unavailable", {retry_at: "2026-11-10T14:21:00Z"}, null, null)
      assert.match(deliveryNote(p.state(), runs).text, /^Can't be read now · trying again at /)
      assert.equal(p.state().runs.length, 1)

      p.tell("runs.changes", "resync")
      p.tell("runs.changes", "runs.changes", failed("ex-2"), 1)
      p.tell("runs.changes", "snapshot")
      assert.equal(deliveryNote(p.state(), runs), null)
      assert.deepEqual(p.state().runs.map((r) => r.execution_id), ["ex-2"])

      p.tell("runs.changes", "denied", {class: "forbidden", message: "x", stage: "admission"})
      assert.deepEqual(deliveryNote(p.state(), runs), {state: "denied", text: "No longer open to this canvas."})
      assert.deepEqual(p.state().runs, [])
    } finally {
      p.stop()
    }
  })

  test("its types declare the SDK as it stands: settings at a ref, the handle's suspended state, and revision and at", () => {
    assert.match(model(), /settings\(page: string, ref\?: string \| null\): void/)
    assert.match(model(), /export type StreamState = "live" \| "unavailable" \| "suspended" \| "stale" \| "denied" \| "ended"/)
    assert.match(model(), /revision\?: number \| null;\s*at\?: string \| null;/)
    assert.match(readFileSync(new URL("src/cyfr.d.ts", VERSION), "utf8"), /declare const cyfr: import\("\.\/model"\)\.Sdk;/)
  })
})

describe("what needs attention", () => {
  // 17 of 20 failed: 15 for want of a setup across five reagents, two for
  // want of something unavailable; three finished.
  const day = () => {
    const items = []
    const names = ["openai", "openrouter", "http", "files", "weather"]
    for (let i = 0; i < 15; i++) {
      items.push(failedFor(`g${i}`, `r:local.${names[i % 5]}:2.0.0`, "setup_required", "needs_setup"))
    }
    items.push(failedFor("c1", "r:local.http:2.0.1", "unavailable", "unavailable"))
    items.push(failedFor("c2", "r:local.openrouter:2.0.0", "unavailable", "unavailable"))
    for (let i = 0; i < 3; i++) items.push(run(`ok${i}`, "completed", {reference: "r:local.files:1.0.0", duration_ms: 289}))
    return folded(...items)
  }

  test("groups failures by the cause they read as, each stated once with the entries it hit and their counts", () => {
    const [setup, unavailable, ...rest] = causes(day())
    assert.deepEqual(rest, [])
    assert.equal(setup.count, 15)
    assert.equal(setup.cause, "needs_setup")
    assert.equal(setup.short, "Needs setup")
    assert.deepEqual(
      setup.entries.map((e) => [e.ref, e.name, e.count]),
      [
        ["r:local.files", "files", 3],
        ["r:local.http", "http", 3],
        ["r:local.openai", "openai", 3],
        ["r:local.openrouter", "openrouter", 3],
        ["r:local.weather", "weather", 3]
      ]
    )
    assert.equal(unavailable.count, 2)
    assert.equal(unavailable.short, "Unavailable")
    assert.deepEqual(unavailable.entries.map((e) => [e.name, e.count]), [["http", 1], ["openrouter", 1]])
  })

  test("failures group by the cause they read as, its words shown, whatever classes it came from", () => {
    const state = folded(
      failed("a", {reference: "r:local.x:1.0.0", error: {class: "forbidden", cause: "refused"}}),
      failed("b", {reference: "r:local.x:1.0.0", error: {class: "not_owner", cause: "refused"}}),
      failed("c", {reference: "r:local.y:1.0.0", error: {class: "not_owner", cause: "refused"}}),
      failed("d", {reference: "r:local.openai:1.0.0", error: {class: "setup_required", cause: "needs_setup"}}),
      failed("e", {reference: "r:local.openai:1.0.0", error: {class: "setup_required", cause: "needs_setup"}}),
      failed("f", {reference: "r:local.z:1.0.0", error: {class: "internal", cause: "failed"}}),
      failed("g", {reference: "r:local.z:1.0.0", error: null}),
      failed("h", {reference: "r:local.z:1.0.0", error: {class: "internal", cause: "a later cause"}}),
      failed("i", {reference: "r:local.z:1.0.0", error: {class: "uncertain", cause: "uncertain"}})
    )
    assert.deepEqual(
      causes(state).map((c) => [c.cause, c.short, c.count, c.entries.map((x) => [x.name, x.count])]),
      [
        ["failed", "Failed", 3, [["z", 3]]],
        ["refused", "Refused", 3, [["x", 2], ["y", 1]]],
        ["needs_setup", "Needs setup", 2, [["openai", 2]]],
        ["uncertain", "Outcome uncertain", 1, [["z", 1]]]
      ]
    )
  })

  // A run that stopped at a question has ended: its words say so, and only a
  // pending question (the system layer's pill) says waiting.
  test("a run that stopped at a question is no failure: its row says so in the past tense, and no cause reads as waiting", () => {
    const state = folded(
      failed("a", {reference: "r:local.weather:1.0.0", error: {class: "confirmation_required", cause: "stopped_at_question"}}),
      failed("b", {reference: "r:local.weather:1.0.0", error: {class: "confirmation_required", cause: "stopped_at_question"}})
    )
    assert.deepEqual(causes(state), [])
    assert.deepEqual(recentRows(state, 8).rows.map((row) => [row.status, row.reason]), [["warn", "Stopped at a question"], ["warn", "Stopped at a question"]])
    assert.equal(today(state).sentence, "None of your last 2 runs failed; 2 stopped at a question.")
    const causesOfPayload = ["failed", "cancelled", "timed_out", "refused", "needs_setup", "stopped_at_question",
      "rate_limited", "unavailable", "bad_input", "not_found", "uncertain"]
    assert.deepEqual(causesOfPayload.map(shortReason).filter((said) => /wait/i.test(said)), [])
  })

  test("a run given input it could not use is no failure either, and every other cause is one", () => {
    const state = folded(
      failed("a", {reference: "r:local.weather:1.0.0", error: {class: "invalid_argument", cause: "bad_input"}}),
      failedFor("b", "r:local.weather:1.0.0", "internal", "failed"),
      run("c", "completed")
    )
    assert.deepEqual(causes(state).map(({cause, count}) => [cause, count]), [["failed", 1]])
    assert.deepEqual(recentRows(state, 8).rows.map((row) => [row.id, row.status, row.reason]).find(([id]) => id === "a"), ["a", "warn", "Bad input"])
    assert.equal(today(state).sentence, "1 of your last 3 runs failed.")
    const counted = ["failed", "cancelled", "timed_out", "refused", "needs_setup", "stopped_at_question",
      "rate_limited", "unavailable", "bad_input", "not_found", "uncertain"].filter((cause) => causes(folded(failed("a", {error: {class: "any", cause}}))).length)
    assert.deepEqual(counted, ["failed", "cancelled", "timed_out", "refused", "needs_setup", "rate_limited", "unavailable", "not_found", "uncertain"])
  })

  test("the class is never shown: not \"internal\", nor any other", () => {
    const classes = ["internal", "forbidden", "not_owner", "setup_required", "timeout", "unavailable", "corrupt"]
    const state = folded(
      ...classes.map((cls, i) => failed(`r${i}`, {origin: "interactive", error: {class: cls, cause: "failed"}})),
      failed("bare", {error: null}),
      run("plain", "failed", {error: {class: "internal"}})
    )
    const shown = JSON.stringify([
      causes(state).map(({short, entries}) => [short, entries.map((e) => e.name)]),
      recentRows(state, 20).rows.map(({name, detail, reason, starter}) => [name, detail, reason, starter]),
      today(state).sentence
    ])
    for (const cls of classes) assert.ok(!shown.includes(cls), cls)
    assert.equal(causes(state)[0].class, undefined)
    assert.doesNotMatch(page(), /\.class\b|cause\.shown|\.error\b/)
    assert.doesNotMatch(page(), /message/)
    assert.doesNotMatch(model(), /text\(error\??\.message\)/)
  })

  test("each cause is stated alone and drawn as every other is: no grant is said to fix one", () => {
    const state = folded(failedFor("a", "r:local.openai:2.0.0", "setup_required", "needs_setup"))
    assert.equal(today(state).sentence, "Your last run failed.")
    assert.match(component("CauseRow"), /<Dot status="warn" \/>/)
  })

  test("a failure's entry is its plain name: the canvas offers no Grant and asks the shell to grant nothing", () => {
    const row = component("CauseRow")
    assert.match(row, /cause\.entries\.map\(\(\{ ref, name, count \}\) => \(\s*<span key=\{ref \?\? name\} className="chip">\s*<b>\{name\}<\/b>/)
    assert.doesNotMatch(row, /<button|onClick|Grant/)
    assert.doesNotMatch(sources().join("\n"), /grant/i)
  })

  test("the day says how many runs failed", () => {
    assert.equal(today(day()).sentence, "17 of your last 20 runs failed.")
    const one = folded(
      failedFor("a", "r:local.openai:2.0.0", "setup_required", "needs_setup"),
      failedFor("b", "r:local.openai:2.0.0", "setup_required", "needs_setup"),
      run("c", "completed")
    )
    assert.equal(today(one).sentence, "2 of your last 3 runs failed.")
    const stopped = (id) => failed(id, {error: {class: "confirmation_required", cause: "stopped_at_question"}})
    const mixed = [{...run("a", "completed"), answered: "err"}, stopped("b"), stopped("c"), run("d", "completed")]
    assert.equal(today(folded(...mixed)).sentence, "None of your last 4 runs failed; 1 ended with an error, 2 stopped at a question.")
    assert.equal(today(folded(run("a", "completed"), run("b", "completed"))).sentence, "None of your last 2 runs failed.")
    assert.equal(today(snapshotted(folded(run("a", "started")), "runs.changes")).sentence, "")
    assert.equal(today(snapshotted(EMPTY, "runs.changes")).sentence, "")
    assert.equal(today(EMPTY).sentence, "")
  })

  test("one last run that did not fail is said by how it ended", () => {
    const said = (item) => today(folded(item)).sentence
    assert.equal(said(run("a", "completed")), "Your last run finished.")
    assert.equal(said({...run("a", "completed"), answered: "err"}), "Your last run ended with an error.")
    assert.equal(said(failed("a", {error: {class: "confirmation_required", cause: "stopped_at_question"}})), "Your last run stopped at a question.")
    assert.equal(said(failed("a", {error: {class: "invalid_argument", cause: "bad_input"}})), "Your last run was given input it could not use.")
    assert.equal(said(run("a", "cancelled")), "Your last run was cancelled.")
  })

  test("short reasons come from the cause, and a cause the canvas has no words for reads as failed", () => {
    assert.equal(shortReason("needs_setup"), "Needs setup")
    assert.equal(shortReason("timed_out"), "Timed out")
    assert.equal(shortReason("stopped_at_question"), "Stopped at a question")
    assert.equal(shortReason("uncertain"), "Outcome uncertain")
    for (const cause of ["failed", "", "constructor", "a cause from a later server", "waits_for_you"]) {
      assert.equal(shortReason(cause), "Failed", cause)
    }
  })
})

describe("a run that answered with an error", () => {
  // The stream's `answered`, `ok` or `err`, absent until a run has answered.
  const answered = (id, value) => ({...run(id, "completed"), answered: value})

  test("is drawn as ended with an error, never as finished, and is no failure: its row, its square, the day's sentence and what needs attention", () => {
    const state = folded(answered("a", "err"), answered("b", "ok"), run("c", "completed"), run("d", "started"))
    assert.deepEqual(strip(state), [
      {status: "run", said: "Running"},
      {status: "ok", said: "Finished"},
      {status: "ok", said: "Finished"},
      {status: "warn", said: "Ended with an error"}
    ])
    const rows = Object.fromEntries(recentRows(state, 8).rows.map((row) => [row.id, row]))
    assert.deepEqual([rows.a.status, rows.a.reason], ["warn", "Ended with an error"])
    // One that answered well, and one that carries no `answered`, read as today.
    assert.deepEqual([rows.b.status, rows.b.reason, rows.c.status, rows.c.reason], ["ok", "Finished", "ok", "Finished"])
    assert.deepEqual([answeredWithError(answered("a", "err")), answeredWithError(answered("b", "ok")), answeredWithError(run("c", "completed"))], [true, false, false])
    // A run still under way has not answered, whatever it carries.
    assert.equal(answeredWithError({...run("d", "started"), answered: "err"}), false)
    assert.equal(today(state).sentence, "None of your last 3 runs failed; 1 ended with an error.")
    assert.deepEqual(causes(state), [])
  })

  test("names who started it and opens its run's page, as a failure does", () => {
    const state = folded({...answered("a", "err"), origin: "schedule"})
    const [row] = recentRows(state, 8).rows
    assert.equal(row.starter, "by a schedule")
    const {cyfr, calls} = shell()
    showRun(cyfr, row)
    assert.deepEqual(calls.settings, [["executions", "a"]])
    assert.match(component("Run"), /\{row\.opens \? \(\s*<button className="link"/)
  })
})

describe("recent runs", () => {
  test("a strip of each held run, newest first, by its outcome", () => {
    const state = folded(run("a", "completed"), run("b", "failed"), run("c", "cancelled"), run("d", "started"))
    assert.deepEqual(strip(state).map(({status}) => status), ["run", "warn", "bad", "ok"])
    // A cancelled run's row stays plain.
    const [, cancelled] = recentRows(folded(run("c", "cancelled", {origin: "interactive"}), run("d", "started")), 8).rows
    assert.deepEqual([cancelled.status, cancelled.opens, cancelled.starter], ["warn", false, null])
  })

  test("rows with a name, its kind and version, a short reason and a duration, then how many more", () => {
    const items = Array.from({length: 12}, (_, i) =>
      run(`r${i}`, i % 2 ? "failed" : "completed", {
        duration_ms: 1500,
        error: i % 2 ? {class: "timeout", cause: "timed_out"} : null
      })
    )
    const {rows, more} = recentRows(folded(...items), 8)
    assert.equal(rows.length, 8)
    assert.equal(more, 4)
    assert.deepEqual(rows[0], {
      id: "r11",
      status: "bad",
      name: "r11",
      detail: "reagent · 1.0.0",
      reason: "Timed out",
      duration: "1.5 s",
      opens: true,
      starter: null
    })
    assert.equal(rows[1].reason, "Finished")
  })

  test("the wire's runs fold into rows: the failed one a schedule started names it, the running one no one", () => {
    const events = fixture.stream_events["runs.changes"].map(({event}) => event)
    assert.deepEqual(events.map((e) => [e.execution_id, e.origin]), [
      ["exec_vector_running", "interactive"],
      ["exec_vector_failed", "schedule"]
    ])
    const {rows} = recentRows(folded(...events), 8)
    assert.deepEqual(rows.map((row) => [row.id, row.starter]), [
      ["exec_vector_failed", "by a schedule"],
      ["exec_vector_running", null]
    ])
  })

  test("a failure names who started it in the canvas's four words, and an origin it has no words for names no one", () => {
    const origins = {interactive: "by you", programmatic: "by an agent or script", schedule: "by a schedule", webhook: "by a webhook"}
    for (const [origin, words] of Object.entries(origins)) {
      assert.equal(starter(origin), words)
      const [row] = recentRows(folded(failed("ex-1", {origin})), 8).rows
      assert.equal(row.starter, words)
    }
    for (const origin of [null, undefined, "", "cron", "Interactive", "constructor", 7, {}]) {
      assert.equal(starter(origin), null, String(origin))
    }
    const unknown = recentRows(folded(failed("a", {origin: "a later origin"}), failed("b", {origin: null}), failed("c")), 8).rows
    assert.deepEqual(unknown.map((row) => row.starter), [null, null, null])
    // A run that did not fail names no one.
    assert.equal(recentRows(folded(run("ok", "completed", {origin: "interactive"})), 8).rows[0].starter, null)
    // The words are held in one place.
    for (const words of Object.values(origins)) {
      assert.equal(sources().join("\n").split(`"${words}"`).length - 1, 1, words)
    }
  })

  test("a failure opens its run's page, the Executions page at that run, from a tap", () => {
    const {cyfr, calls} = shell()
    const [row] = recentRows(folded(failed("exec_42", {origin: "schedule", retryable: true})), 8).rows
    showRun(cyfr, row)
    assert.deepEqual(calls.settings, [["executions", "exec_42"]])
    assert.match(page(), /row\.opens \? \(\s*<button className="link"[^>]*onClick=\{\(\) => showRun\(cyfr, row\)\}/)
  })

  test("a failed run's row offers no Retry: its one tap opens its run's page, and the row reads the run alone", () => {
    const [row] = recentRows(folded(failed("ex-1", {origin: "schedule", retryable: true})), 8).rows
    assert.equal("retry" in row, false)
    const drawn = component("Run")
    assert.equal(drawn.match(/onClick=/g).length, 1)
    assert.doesNotMatch(drawn, /Retry|retry/)
    assert.doesNotMatch(model(), /retryRun|RETRY_REFUSED|"retry-run"/)
  })
})

describe("schedules", () => {
  const now = new Date("2026-10-30T09:00:00Z")
  const schedule = (id, extra) => ({kind: "changed", schedule_id: id, name: `Schedule ${id}`, ...extra})
  const held = (...items) => foldAll("schedules.changes", items)

  test("each row says when it runs next and last, and its runs and errors", () => {
    const state = held(
      schedule("s1", {status: "active", next_run_at: "2026-10-30T09:30:00Z", last_run_at: "2026-10-29T09:00:00Z", run_count: 12, error_count: 1}),
      schedule("s2", {status: "paused", next_run_at: null, last_run_at: null}),
      schedule("s3", {status: "needs_consent", next_run_at: null, last_run_at: null})
    )
    const [first, second, third] = scheduleRows(state, now)
    assert.deepEqual([first.paused, second.paused, third.paused], [false, true, false])
    assert.equal(first.next, relative("2026-10-30T09:30:00Z", now, ""))
    assert.match(first.next, /30 minutes/)
    assert.match(first.last, /yesterday|1 day|24 hours/)
    assert.equal(first.tally, "12 runs, 1 error")
    assert.equal(first.lastOutcome, null)
    assert.equal(first.lastFailure, null)
    assert.equal(second.next, "paused")
    assert.equal(second.last, "never")
    assert.equal(second.tally, "0 runs, 0 errors")
    const once = scheduleRows(held(schedule("s4", {status: "active", run_count: 1, error_count: 2})), now)[0]
    assert.equal(once.tally, "1 run, 2 errors")
  })

  test("the week ahead shows each live schedule's next run on its day, by name, and reads no cron", () => {
    const state = held(
      schedule("daily", {cron_expression: "0 7 * * *", next_run_at: "2026-10-31T07:00:00Z"}),
      schedule("odd", {cron_expression: "not cron", next_run_at: "2026-11-01T12:00:00Z"}),
      schedule("every-minute", {cron_expression: "* * * * *", next_run_at: "2026-10-30T09:01:00Z"}),
      schedule("later", {cron_expression: "0 0 1 1 *", next_run_at: "2027-01-01T00:00:00Z"}),
      schedule("unplanned", {cron_expression: "0 7 * * *"}),
      schedule("paused", {status: "paused", cron_expression: "* * * * *", next_run_at: "2026-10-30T09:01:00Z"})
    )
    const days = week(state, now)
    assert.equal(days.length, 7)
    assert.equal(days[0].today, true)
    // The next run alone, on its day: a schedule that fires every minute
    // shows once, today; the daily one on the day of its next run only.
    assert.deepEqual(
      days.map((d) => d.next),
      [["Schedule every-minute"], ["Schedule daily"], ["Schedule odd"], [], [], [], []]
    )
  })

  test("relative times read in words, and no time reads as the given word", () => {
    assert.equal(relative(null, now, "never"), "never")
    assert.equal(relative("garbage", now, "never"), "never")
    assert.equal(relative("2026-10-30T08:59:50Z", now, ""), "just now")
    assert.match(relative("2026-10-30T06:00:00Z", now, ""), /3 hours ago/)
  })
})

describe("a schedule's row", () => {
  test("draws no Pause or Resume: it says how the schedule stands, and the person pauses one on the Schedules page or asks Aqua", () => {
    const rows = scheduleRows(
      foldAll("schedules.changes", [
        {kind: "changed", schedule_id: "sch_1", name: "Morning", status: "active"},
        {kind: "changed", schedule_id: "sch_2", name: "Evening", status: "paused"}
      ]),
      new Date("2026-10-30T09:00:00Z")
    )
    assert.deepEqual(rows.map((row) => [row.name, row.paused, "control" in row]), [["Morning", false, false], ["Evening", true, false]])
    const drawn = component("Schedule")
    assert.doesNotMatch(drawn, /<button|onClick|Pause|Resume/)
    assert.doesNotMatch(model(), /pressSchedule|"pause-schedule"|"resume-schedule"/)
  })
})

describe("the sections the person hides", () => {
  const prefs = (widgets, revision = 1) => ({prefs: {document: {widgets, canvas: {}}, revision}})

  test("are the document's widgets whose entry says on: false, from the open and each canvas event", async () => {
    const shell = sdk()
    shell.cyfr.canvas = prefs({runs: {on: false}, schedules: {on: true}})
    const states = []
    const stop = start(shell.cyfr, (state) => states.push(state))
    shell.calls.covered([])
    assert.deepEqual(hidden(states.at(-1)), ["runs"])

    shell.calls.canvas(prefs({attention: {on: false}, schedules: {on: false, rect: {x: 0, y: 0, w: 10, h: 10}}}, 2))
    assert.deepEqual(hidden(states.at(-1)), ["attention", "schedules"])
    // What reads as no document leaves the one held.
    for (const value of [null, {prefs: null}, {prefs: {document: "x", revision: 3}}]) shell.calls.canvas(value)
    assert.deepEqual(hidden(states.at(-1)), ["attention", "schedules"])
    stop()

    assert.deepEqual(hidden(EMPTY), [])
    assert.equal(isShown({widgets: {runs: {on: "false"}}}, "runs"), true)
    assert.equal(isShown(null, "runs"), true)
    assert.deepEqual(hidden(canvas(EMPTY, prefs({runs: {on: false}}))), ["runs"])
  })

  test("a hide or a show writes that widget's on alone", async () => {
    const shell = sdk()
    shell.answers.prefs.push({outcome: "saved", document: {widgets: {runs: {on: false}}, canvas: {}}, revision: 2})
    assert.equal((await showWidget(shell.cyfr, "runs", false)).outcome, "saved")
    shell.answers.prefs.push({outcome: "refused", reason: "invalid_argument", document: {widgets: {}, canvas: {}}, revision: 2})
    assert.equal((await showWidget(shell.cyfr, "runs", true)).outcome, "refused")
    shell.answers.prefs.push({outcome: "cancelled"})
    assert.equal((await showWidget(shell.cyfr, "schedules", false)).outcome, "cancelled")
    assert.deepEqual(shell.calls.prefs, [
      {widgets: {runs: {on: false}}},
      {widgets: {runs: {on: true}}},
      {widgets: {schedules: {on: false}}}
    ])
  })

  test("a stale write is not written again: one tap, one write, its answer the document now held", async () => {
    const shell = sdk()
    const current = {widgets: {schedules: {on: false}}, canvas: {}}
    shell.answers.prefs.push({outcome: "stale", document: current, revision: 7})
    const answer = await showWidget(shell.cyfr, "runs", false)
    assert.deepEqual(answer, {outcome: "stale", document: current, revision: 7})
    assert.deepEqual(shell.calls.prefs, [{widgets: {runs: {on: false}}}])
  })
})

describe("the thread's cards", () => {
  test("are read by the stream's envelope: an item named by its id, a reset never kept", () => {
    assert.equal(vector.stream, CARDS)
    assert.equal(vector.envelope.key, "id")
    assert.deepEqual(vector.envelope.reread, ["reset"])
    assert.deepEqual(CARD_ITEMS, ["card", "job", "file", "thread"])
    const state = pictured(workspace)
    assert.equal(state.cards.size, workspace.picture.length)
    const reset = fold(state, CARDS, {id: workspace.subject, kind: "reset", revision: 900, at: "2026-12-05T10:00:00Z"}, 900)
    assert.equal(reset, state)
  })

  test("on the daily thread: a waiting card first, a group with its count, each workspace thread's summary, and how many more are open", () => {
    const view = board(pictured(daily))
    // Every card the picture draws is drawn once, none lost and none added.
    assert.deepEqual(drawn(view).map((card) => card.id).sort(), [...daily.cards].sort())

    const [first] = view.open
    assert.equal(first.title, "Lunch with Sam on Friday?")
    const item = daily.picture.find((i) => i.id === first.id)
    assert.deepEqual([first.mark, first.waits, first.asks, first.question], ["Needs you", true, "one", item.question])
    assert.deepEqual(first.choices, [
      {label: "Yes", picked: false},
      {label: "No", picked: false}
    ])

    const errands = titled(view, "Errands")
    assert.equal(errands.kind, "group")
    assert.equal(errands.count, "1 of 2 tasks done")
    assert.ok(view.open.includes(errands))
    const parcel = errands.inside.find((card) => card.title === "Pick up the parcel")
    assert.deepEqual(parcel.jobs.map((job) => [job.member, job.status]), [["Lin", "at work"]])

    assert.deepEqual(view.threads, [
      {id: workspace.subject, title: "Move the blog", status: "Needs you", waits: true, count: "1 of 2 tasks done", atWork: ["Ada"]}
    ])
    assert.equal(view.openMore, 30)
    assert.match(page(), /\{view\.openMore > 0 && <p className="more">\{view\.openMore\} more open<\/p>\}/)
    // Yesterday's open card is among today's.
    assert.ok(titled(view, "Call the plumber"))
  })

  test("Send answers with what the form holds, Dismiss dismisses, each a list of one; a press on a summary asks for that thread", async () => {
    const view = board(pictured(daily))
    const [question] = view.open
    const {cyfr, calls, answers} = shell()
    answers.card.push({outcome: "accepted"}, {outcome: "accepted"}, {outcome: "accepted"})
    // A card that asks one: a second pick takes the first one's place.
    const picked = pick(pick(BLANK, question, 0), question, 1)
    assert.equal(await answerCard(cyfr, question, picked), null)
    assert.equal(await answerCard(cyfr, question, {...picked, words: "  if it is not raining  "}), null)
    assert.equal(await dismissCard(cyfr, question), null)
    assert.deepEqual(calls.card, [
      [{card: question.id, act: "answer", question: question.question, picked: [1]}],
      [{card: question.id, act: "answer", question: question.question, picked: [1], words: "if it is not raining"}],
      [{card: question.id, act: "dismiss"}]
    ])
    showThread(cyfr, view.threads[0])
    assert.deepEqual(calls.settings, [["aqua", workspace.subject]])

    // A send not taken says so where the person pressed: a question that
    // changed since it was drawn is refused by the store as a conflict.
    answers.card.push(
      {outcome: "refused", reason: "invalid_argument", at: 0},
      {outcome: "refused", reason: "conflict", at: 0},
      {outcome: "cancelled"},
      {outcome: "refused", reason: "uncertain"}
    )
    assert.equal(await dismissCard(cyfr, question), "This card has changed")
    assert.equal(await answerCard(cyfr, question, picked), "This card has changed")
    assert.equal(await dismissCard(cyfr, question), "Nothing was sent")
    assert.equal(await dismissCard(cyfr, question), "No answer came, so it is not known whether your change was saved: check the card before trying again")

    assert.match(page(), /onClick=\{\(\) => send\(\(\) => answerCard\(cyfr, card, draft\)\)\}>\s*\{sending \? "Sending…" : "Send"\}/)
    // Dismiss, with Edit, is drawn on an open card alone: a finished one
    // takes no act.
    assert.match(
      component("CardItem"),
      /\{!card\.closed && \(\s*<footer className="acts">[\s\S]*?onClick=\{\(\) => dismissCard\(cyfr, card\)\.then\(say\)\}>\s*\{card\.dismiss\}[\s\S]*?<\/footer>\s*\)\}/
    )
    assert.match(page(), /onClick=\{\(\) => showThread\(cyfr, thread\)\}/)
  })

  test("a card that asks many sends two picks and words in one answer, and a press lets a pick go", async () => {
    const many = titled(board(pictured(workspace)), "What comes over from the old blog?")
    assert.equal(many.asks, "many")
    const {cyfr, calls, answers} = shell()
    answers.card.push({outcome: "accepted"})
    const draft = {...pick(pick(pick(pick(BLANK, many, 2), many, 0), many, 1), many, 1), words: "and the drafts"}
    assert.deepEqual(draft.picked, [0, 2])
    assert.equal(await answerCard(cyfr, many, draft), null)
    assert.deepEqual(calls.card, [[{card: many.id, act: "answer", question: many.question, picked: [0, 2], words: "and the drafts"}]])
  })

  test("the answer form: a words box on every asking card, a draft that lives as long as its question, and an empty Send that says so and sends nothing", async () => {
    const view = board(pictured(daily))
    const [one] = view.open
    const {cyfr, calls} = shell()

    // A words box beside the choices on every asking card, one included,
    // and a form only while the card waits.
    assert.match(page(), /\{card\.question \? \(\s*<AnswerForm key=\{card\.form\} card=\{card\} say=\{say\} \/>/)
    assert.match(page(), /<textarea\s+aria-label="Your answer in words"/)
    assert.doesNotMatch(page(), /card\.asks === "one" &&/)
    const words = {id: "msg_019d2a41-0400-7b20-9c4d-5e6f7a8b9c0d", kind: "card", card_key: "C9", title: "Why?", stands: "open", mark: "open", waits: true, asks: "words", choices: null, question: "0011223344556677", order: 1}
    const asked = titled(board(pictured(daily, [...daily.picture, words])), "Why?")
    assert.deepEqual([asked.asks, asked.question, asked.choices], ["words", "0011223344556677", []])
    const answered = titled(board(pictured(daily, [...daily.picture, {...words, waits: false, answer: {picked: [], words: "Because", at: "2026-12-05T10:00:00Z"}}])), "Why?")
    assert.deepEqual([answered.question, answered.words], ["", "Because"])

    // The form is keyed by the card and its question: a new picture of the
    // same question keeps the draft, a changed question starts afresh.
    const item = daily.picture.find((i) => i.id === one.id)
    const again = board(pictured(daily, [...daily.picture, {...item, revision: 999, title: "Lunch with Sam, Friday?"}])).open[0]
    const changed = board(pictured(daily, [...daily.picture, {...item, revision: 999, question: "ffeeddccbbaa9988"}])).open[0]
    assert.equal(again.form, one.form)
    assert.notEqual(changed.form, one.form)
    assert.equal(one.form, `${one.id}:${one.question}`)

    // Send with nothing picked or written says so and sends nothing.
    assert.equal(await answerCard(cyfr, one, BLANK), EMPTY_ANSWER)
    assert.equal(await answerCard(cyfr, one, {picked: [], words: "   "}), EMPTY_ANSWER)
    assert.equal(answerAct(one, pick(pick(BLANK, one, 0), one, 0)), null)
    assert.deepEqual(calls.card, [])
    assert.equal(EMPTY_ANSWER, "Pick a choice or write an answer first")
  })

  test("a draft is the model's, by card and question: a card Aqua moves into a group while the person types keeps its picks and words, and an answer that stands lets it go", async () => {
    const [one] = board(pictured(daily)).open
    const item = daily.picture.find((i) => i.id === one.id)
    const errands = daily.picture.find((i) => i.title === "Errands")
    assert.deepEqual(draftOf(one), BLANK)
    const started = keepDraft(one, {...pick(BLANK, one, 0), words: "after the review"})

    // Aqua changes only where the card sits: under the group Errands.
    const view = board(pictured(daily, [...daily.picture, {...item, revision: 999, inside: errands.id}]))
    const moved = titled(view, "Errands").inside.find((card) => card.id === one.id)
    assert.ok(moved && !view.open.some((card) => card.id === one.id))
    assert.deepEqual(draftOf(moved), {picked: [0], words: "after the review"})
    assert.equal(draftOf(moved), started)

    // The form drawn reads its draft from the model and keeps each change
    // there, never in a state of its own that a new mount starts blank.
    assert.match(page(), /const \[draft, setShown\] = useState<Draft>\(\(\) => draftOf\(card\)\);\s*const \[sending, setSending\] = useState\(false\);\s*\/\/ [^\n]*\n\s*const setDraft = \(next: Draft\) => setShown\(\(held\) => keepDraft\(card, redraft\(held, next, sending\)\)\);/)
    assert.doesNotMatch(page(), /useState<Draft>\(BLANK\)/)

    const {cyfr, answers} = shell()
    answers.card.push({outcome: "refused", reason: "conflict", at: 0}, {outcome: "accepted"})
    assert.equal(await answerCard(cyfr, moved, draftOf(moved)), "This card has changed")
    assert.equal(draftOf(moved), started)
    assert.equal(await answerCard(cyfr, moved, draftOf(moved)), null)
    assert.deepEqual(draftOf(moved), BLANK)
  })

  test("an answer's words run to 4,096 code points as CYFR counts them: 4,096 emoji are sent whole, and words past the bound are cut by the box and never sent", async () => {
    const [one] = board(pictured(daily)).open
    const {cyfr, calls, answers} = shell()
    answers.card.push({outcome: "accepted"})
    assert.equal(WORDS_MAX, 4096)

    // 4,096 emoji are 8,192 UTF-16 units, which a maxLength of 4,096 cut
    // in half; the box keeps them all and cuts the 4,097th.
    const emoji = "😀".repeat(4096)
    assert.equal(boundWords(emoji), emoji)
    assert.equal(boundWords(emoji + "😀"), emoji)
    assert.equal(boundWords("e\u0301".repeat(2049)), "e\u0301".repeat(2048))
    assert.equal(await answerCard(cyfr, one, {picked: [], words: emoji}), null)
    assert.deepEqual(calls.card, [[{card: one.id, act: "answer", question: one.question, words: emoji}]])

    // Words past the bound that reach Send are said too long, not sent.
    assert.equal(await answerCard(cyfr, one, {picked: [0], words: "e\u0301".repeat(2049)}), TOO_LONG)
    assert.equal(await answerCard(cyfr, one, {picked: [], words: "a".repeat(4097)}), TOO_LONG)
    assert.equal(calls.card.length, 1)
    assert.equal(TOO_LONG, "This answer is too long: at most 4,096 characters")

    assert.doesNotMatch(page(), /maxLength/)
    assert.match(page(), /onChange=\{\(event\) => setDraft\(\{ \.\.\.draft, words: boundWords\(event\.target\.value\) \}\)\}/)
  })

  test("a Save pressed while one is on its way does nothing: Edit closes only on the first Save's own acceptance and stays open with why when it is refused", async () => {
    const pages = titled(board(pictured(workspace)), "Write the pages")
    const {cyfr, calls, answers} = shell()
    let refuse
    answers.card.push(new Promise((resolve) => (refuse = resolve)), {outcome: "accepted"})
    const sending = []
    const edit = openEdit(pages)
    const values = {title: "Write the four pages", text: pages.text}

    const first = saveEdit(cyfr, edit, values, (on) => sending.push(on))
    assert.equal(await saveEdit(cyfr, edit, values, (on) => sending.push(on)), undefined)
    assert.deepEqual([calls.card.length, sending], [1, [true]])
    refuse({outcome: "refused", reason: "conflict", at: 0})
    assert.equal(await first, "This card has changed")
    assert.deepEqual(sending, [true, false])

    // The refused Save may be pressed again, and its acceptance closes Edit.
    assert.equal(await saveEdit(cyfr, edit, values), null)
    assert.equal(calls.card.length, 2)

    // The page offers no Save while one is on its way, ignores a Save that
    // sent nothing, and closes Edit on an acceptance alone.
    assert.match(page(), /\{saveable\(open\.edit, card\) && \(\s*<button\s+type="button"\s+className="chip main"\s+onClick=\{\(\) => saveEdit\(cyfr, open\.edit, open\.values, redraw\)\.then\(saved\)\}\s*>\s*Save/)
    assert.match(page(), /if \(reason === undefined\) return;\s*if \(reason === null\) close\(\);\s*say\(reason\);/)
  })

  test("Edit changes a card in place: Save sends only the fields changed from what Edit opened on, and the same Save twice sends one change", async () => {
    const pages = titled(board(pictured(workspace)), "Write the pages")
    const {cyfr, calls, answers} = shell()
    answers.card.push({outcome: "accepted"}, {outcome: "refused", reason: "conflict", at: 0}, {outcome: "accepted"})

    const edit = openEdit(pages)
    assert.deepEqual(edit.read, {title: "Write the pages", text: pages.text})
    // Aqua changes the text meanwhile; the person changed only the title,
    // so the text Aqua wrote stands.
    const values = {title: "Write the four pages", text: pages.text}
    assert.equal(await saveEdit(cyfr, edit, values), null)
    assert.equal(await saveEdit(cyfr, edit, values), undefined)
    assert.deepEqual(calls.card, [[{card: pages.id, act: "change", set: {title: "Write the four pages"}, base: pages.revision}]])

    // Nothing changed sends nothing; a refused Save may be pressed again.
    assert.equal(editAct(openEdit(pages), {title: pages.title, text: pages.text}), null)
    const other = openEdit(pages)
    assert.equal(await saveEdit(cyfr, other, {title: pages.title, text: "New text"}), "This card has changed")
    assert.equal(await saveEdit(cyfr, other, {title: pages.title, text: "New text"}), null)
    assert.deepEqual(calls.card.slice(1), [
      [{card: pages.id, act: "change", set: {text: "New text"}, base: pages.revision}],
      [{card: pages.id, act: "change", set: {text: "New text"}, base: pages.revision}]
    ])

    assert.match(page(), /\{!card\.closed && \(\s*<footer className="acts">\s*\{!open && \(\s*<button className="chip quiet" title="Change its title and text" onClick=\{begin\}>\s*Edit/)
    assert.doesNotMatch(page(), /openChat|Answer in the chat/)
  })

  test("on a workspace thread: a task shows its member, the job's state and when it was handed over and ended, a group its count, and a job with no card shows on its own", (t) => {
    // The picture's day, in the person's zone.
    t.mock.timers.enable({apis: ["Date"], now: Date.parse("2026-12-05T12:00:00Z")})
    const state = pictured(workspace, workspace.picture, bound(zoned("UTC"), threadOf(workspace)))
    const view = board(state)
    assert.deepEqual(drawn(view).map((card) => card.id).sort(), [...workspace.cards].sort())
    assert.deepEqual([view.title, view.status, view.count, view.atWork], ["Move the blog", "Needs you", "1 of 2 tasks done", ["Ada"]])

    const group = titled(view, "Ship the site")
    assert.deepEqual([group.kind, group.count], ["group", "1 of 2 tasks done"])
    const pages = group.inside.find((card) => card.title === "Write the pages")
    assert.deepEqual(pages.jobs.map((job) => [job.member, job.status, job.asked, job.ended]), [["Ada", "at work", clockOf("2026-12-05T09:06:00Z"), ""]])
    assert.equal(pages.files.length, 20)
    assert.deepEqual(group.inside.map((card) => [card.title, card.closed]), [["Write the pages", false], ["Pick the theme", true]])

    assert.deepEqual(view.jobs, [
      {
        id: "req_019d2a42-0002-7c30-8d4e-6f7a8b9c0d1e",
        member: "Lin",
        title: "Count the old pages",
        status: "done",
        asked: clockOf("2026-12-05T09:01:00Z"),
        ended: clockOf("2026-12-05T09:14:00Z")
      }
    ])
    // Each job's times are drawn beside its state, on a card and on its own.
    assert.equal(page().match(/<span className="muted">\{job\.status\}<\/span> <JobTimes job=\{job\} \/>/g).length, 2)
    assert.match(page(), /\{job\.asked\}\s*\{job\.ended && ` – \$\{job\.ended\}`\}/)
    // Both questions wait, first.
    assert.deepEqual(view.open.slice(0, 2).map((card) => card.title), ["Where should it run?", "What comes over from the old blog?"])
    // A workspace thread's canvas lists no thread.
    assert.deepEqual(view.threads, [])
    assert.match(page(), /state\.thread\?\.kind === "daily" && view\.threads\.length \+ view\.threadsMore > 0 && \(/)
  })

  test("a file's press shows it", () => {
    const view = board(pictured(workspace))
    const {cyfr, calls} = shell()
    const pages = titled(view, "Write the pages")
    showFile(cyfr, pages.files[0])
    assert.deepEqual(calls.show, [pages.files[0].id])
    assert.equal(pages.files[0].id, "msg_019d2a41-0100-7b20-9c4d-5e6f7a8b9c0d/page-01.md")
    assert.deepEqual(calls.card, [])
    assert.match(page(), /onClick=\{\(\) => showFile\(cyfr, file\)\}/)
  })

  test("a card draws by its standard fields: params it does not read change nothing, and a kind it does not know is drawn plain", () => {
    const state = pictured(workspace)
    const without = pictured(workspace, workspace.picture.map((item) => (item.kind === "card" ? {...item, params: null} : item)))
    assert.deepEqual(board(without), board(state))
    const habit = titled(board(state), "Walk at noon")
    assert.equal(habit.kind, "")
    // An open card that waits for nothing carries no mark.
    assert.equal(habit.mark, "")
  })

  test("a card's mark says Needs you, Answered, Done or Dropped, and nothing on any other open card", () => {
    const card = (id, fields = {}) => ({kind: "card", id, title: id, card_kind: "question", stands: "open", choices: ["12:00", "13:00"], asks: "one", ...fields})
    const drawn = board(
      pictured(workspace, [
        card("waits", {waits: true, question: "q"}),
        card("picked", {answer: {picked: ["12:00"], words: ""}}),
        card("worded", {choices: null, answer: {picked: [], words: "After the call"}}),
        card("plain", {card_kind: "task", choices: null, asks: null}),
        card("done", {stands: "done", answer: {picked: ["13:00"], words: ""}}),
        card("dropped", {stands: "dropped"})
      ])
    )
    const of = (id) => [...drawn.open, ...drawn.closed].find((it) => it.id === id)
    assert.deepEqual(
      ["waits", "picked", "worded", "plain", "done", "dropped"].map((id) => of(id).mark),
      ["Needs you", "Answered", "Answered", "", "Done", "Dropped"]
    )
    assert.deepEqual(["waits", "picked", "done"].map((id) => of(id).answered), [false, true, false])
    // An answered card shows what was answered: the choice picked ticked,
    // the others kept apart, its words after them.
    assert.deepEqual(of("picked").choices, [{label: "12:00", picked: true}, {label: "13:00", picked: false}])
    assert.match(component("CardItem"), /className=\{picked \? "chip picked" : "chip unpicked"\}>\s*\{picked && "✓ "\}/)
    assert.doesNotMatch(model(), /const STANDS[^}]*open:/)
  })

  test("a press on a choice of a card that asks one answers with it at once, with the form's words; one that asks many picks, and Send answers", async () => {
    const one = titled(board(pictured(workspace)), "Where should it run?")
    const many = titled(board(pictured(workspace)), "What comes over from the old blog?")
    assert.deepEqual([choosesAtOnce(one), choosesAtOnce(many)], [true, false])
    const {cyfr, calls, answers} = shell()
    answers.card.push({outcome: "accepted"}, {outcome: "refused", reason: "conflict"})
    assert.equal(await chooseCard(cyfr, one, {picked: [], words: " it keeps the addresses "}, 1), null)
    assert.equal(await chooseCard(cyfr, one, {picked: [0], words: ""}, 2), "This card has changed")
    assert.deepEqual(calls.card, [
      [{card: one.id, act: "answer", question: one.question, picked: [1], words: "it keeps the addresses"}],
      [{card: one.id, act: "answer", question: one.question, picked: [2]}]
    ])
    const form = component("AnswerForm")
    assert.match(form, /onClick=\{\(\) => \(atOnce \? send\(\(\) => chooseCard\(cyfr, card, draft, index\)\) : setDraft\(pick\(draft, card, index\)\)\)\}/)
    // While an answer is on its way the form says so and takes no second
    // press; on a card that asks one, Send stands only for words alone.
    assert.match(form, /if \(sending\) return;\s*setSending\(true\);\s*answer\(\)\.then\(say\)\.finally\(\(\) => setSending\(false\)\);/)
    // Its controls say they are busy and stay enabled, so the focus stays
    // on the one pressed.
    assert.equal([...form.matchAll(/aria-disabled=\{sending\}/g)].length, 2)
    assert.doesNotMatch(form, /\sdisabled=/)
    assert.match(form, /\{\(!atOnce \|\| card\.choices\.length === 0 \|\| draft\.words\.trim\(\) !== "" \|\| sending\) && \(/)
  })

  test("a thread stands in the words Aqua's panel says it in, and its count says tasks", () => {
    const own = workspace.picture.find((item) => item.kind === "thread" && item.id === workspace.subject)
    const said = (status) => board(pictured(workspace, workspace.picture.map((item) => (item === own ? {...item, status} : item)))).status
    assert.deepEqual(["open", "needs_you", "done", "stopped", "error"].map(said), ["Open", "Needs you", "Finished", "Stopped", "Error"])
    const summary = (status) => board(pictured(daily, daily.picture.map((item) => (item.id === workspace.subject ? {...item, status} : item)))).threads[0]
    assert.deepEqual([summary("open").status, summary("done").status, summary("done").count], ["Open", "Finished", "1 of 2 tasks done"])
  })

  test("a thread with no task has finished nothing: one just opened says nothing of how it stands", () => {
    const fresh = {id: "thread_new", kind: "thread", title: "Garden plan", status: "done", done: 0, of: 0, at_work: []}
    const state = snapshotted(fold(resynced(bound(EMPTY, {kind: "workspace", id: "thread_new", title: "Garden plan"}), CARDS), CARDS, fresh, 1), CARDS)
    assert.deepEqual([board(state).title, board(state).status], ["Garden plan", ""])
    const onDaily = board(pictured(daily, [...daily.picture, fresh])).threads.find((thread) => thread.id === "thread_new")
    assert.equal(onDaily.status, "")
    // Its heading says its title alone, with no empty line under it.
    assert.match(component("Heading"), /\{said\.some\(Boolean\) && <p>/)
  })

  test("the daily thread is headed by the date its cards' stream sends, the same in every zone, and never by digits", () => {
    const own = {id: "daily", kind: "thread", title: "2026-12-05", status: null, done: 0, of: 0}
    const opened = bound(EMPTY, {kind: "daily", id: "daily", title: "Today"})
    const told = (state, item = own, revision = 1) => fold(resynced(state, CARDS), CARDS, item, revision)
    for (const zone of ["Pacific/Kiritimati", "Etc/GMT+12"]) assert.equal(today(told(zoned(zone, opened))).date, "Saturday, December 5", zone)
    // The thread's date moves on, and the heading with it.
    assert.equal(today(told(told(opened), {...own, title: "2026-12-06"}, 2)).date, "Sunday, December 6")
    // Before the cards are told, the thread's name alone.
    assert.equal(today(opened).date, "Today")
  })

  test("the week ahead starts from the day the daily thread is headed by, whatever the screen's own date", () => {
    const opened = bound(EMPTY, {kind: "daily", id: "daily", title: "Today"})
    const told = (state, title) => fold(resynced(state, CARDS), CARDS, {id: "daily", kind: "thread", title, status: null, done: 0, of: 0}, 1)
    // 16:01Z: still Sunday the 20th on a screen in UTC, already Monday the 21st in Kiritimati.
    const now = new Date("2026-12-20T16:01:00Z")
    for (const [zone, title, day] of [["Etc/UTC", "2026-12-21", 21], ["Pacific/Kiritimati", "2026-12-20", 20]]) {
      const state = told(zoned(zone, opened), title)
      const [first] = week(state, now)
      assert.deepEqual([today(state).date.endsWith(` ${day}`), first.today, first.day], [true, true, day], zone)
    }
    // A workspace thread names no day: the week starts from the screen's own date.
    const workspaceThread = zoned("Pacific/Kiritimati", bound(EMPTY, {kind: "workspace", id: "thread_w", title: "Garden plan"}))
    assert.equal(week(workspaceThread, now)[0].day, 21)
  })

  test("a thread with nothing on it says so in one line with the way to Aqua, once its cards are told", async () => {
    const own = {id: "daily", kind: "thread", title: "2026-12-18", status: null, done: 0, of: 0}
    const empty = bound(EMPTY, {kind: "daily", id: "daily", title: "2026-12-18"})
    assert.equal(nothingYet(fold(resynced(empty, CARDS), CARDS, own, 1)), false, "before the picture is whole")
    const told = snapshotted(fold(resynced(empty, CARDS), CARDS, own, 1), CARDS)
    assert.equal(nothingYet(told), true)
    assert.equal(emptyWords(told.thread), "Nothing here yet. Ask Aqua for something and its cards show here.")
    assert.equal(nothingYet(pictured(daily)), false)
    // A workspace thread on the daily thread's canvas is something.
    const other = {id: "thread_x", kind: "thread", title: "Garden plan", status: "open"}
    assert.equal(nothingYet(snapshotted(fold(fold(resynced(empty, CARDS), CARDS, own, 1), CARDS, other, 2), CARDS)), false)
    const {cyfr, calls} = shell()
    askAqua(cyfr)
    assert.deepEqual(calls.settings, [["aqua", null]])
    assert.match(component("Nothing"), /<p>\{emptyWords\(state\.thread\)\}<\/p>\s*\{state\.thread\?\.kind !== "shared" && \(\s*<button type="button" className="chip main" onClick=\{\(\) => askAqua\(cyfr\)\}>\s*Ask Aqua/)
  })

  test("an empty thread whose cards cannot be read says that, not that nothing is here, until they are read again", () => {
    const own = {id: "daily", kind: "thread", title: "2026-12-18", status: null, done: 0, of: 0}
    const empty = bound(EMPTY, {kind: "daily", id: "daily", title: "2026-12-18"})
    const told = snapshotted(fold(resynced(empty, CARDS), CARDS, own, 1), CARDS)
    assert.equal(nothingYet(told), true)
    for (const kind of ["unavailable", "stale", "denied"]) {
      const lost = delivered(told, CARDS, kind, "2026-12-18T09:30:00Z")
      assert.equal(nothingYet(lost), false, kind)
      assert.equal(deliveryNote(lost, [CARDS]).state, kind)
    }
    assert.equal(nothingYet(canvasModel.refused(told, CARDS, new Error("Not open to this canvas"))), false)
    // Read again, with nothing on it still, the quiet line is back.
    const back = snapshotted(fold(resynced(delivered(told, CARDS, "unavailable", null), CARDS), CARDS, own, 2), CARDS)
    assert.equal(nothingYet(back), true)
    // Its section, which says how the stream stands, is what is drawn then.
    assert.match(component("Thread"), /if \(nothingYet\(state\)\) \{[\s\S]*?<Nothing state=\{state\} \/>[\s\S]*?\}\s*return \(\s*<>\s*<Section\s*widget="cards"\s*fixed\s*state=\{state\}[\s\S]*?refusal=\{refusal\}\s*streams=\{\[CARDS\]\}/)
  })

  test("an answer on its way is the one shown: no other choice is picked and no other word written until it comes back, and a refused one leaves the draft", () => {
    const sent = {picked: [0], words: "the short ones"}
    assert.equal(canvasModel.redraft(sent, {picked: [0, 1], words: "the short ones"}, true), sent)
    assert.equal(canvasModel.redraft(sent, {...sent, words: "all of them"}, true), sent)
    const next = {picked: [0, 1], words: "the short ones"}
    assert.equal(canvasModel.redraft(sent, next, false), next)
    const form = component("AnswerForm")
    assert.match(form, /readOnly=\{sending\}/)
    assert.doesNotMatch(form.replace(/const setDraft = .*\n/, ""), /setShown\(/)
  })

  test("a group's Edit and Dismiss come before the cards inside it, and its Dismiss says the cards inside go with it, with no count", () => {
    // A group of 51 tasks whose window sends 50, a group whose window sends
    // none of its cards, and a task the picture shows holding one.
    const card = (id, fields = {}) => ({kind: "card", id, title: id, card_kind: "task", stands: "open", ...fields})
    const items = [
      card("big", {card_kind: "group"}),
      ...Array.from({length: 50}, (_, i) => card(`t${i}`, {inside: "big"})),
      card("far", {card_kind: "group"}),
      card("parent"),
      card("child", {inside: "parent"})
    ]
    const view = board(foldAll(CARDS, items, bound(EMPTY, threadOf(workspace))))
    const dismiss = Object.fromEntries(drawn(view).map((c) => [c.id, c.dismiss]))
    assert.equal(titled(view, "big").inside.length, 50)
    assert.deepEqual([dismiss.big, dismiss.far, dismiss.parent], Array(3).fill("Dismiss with all inside"))
    assert.deepEqual([dismiss.t0, dismiss.child], ["Dismiss", "Dismiss"])
    assert.match(page(), /<\/footer>\s*\)\}\s*\{inside\.length > 0 && \(\s*<div className="inside">/)
  })

  // A thread's picture of open and finished cards: three finished, one a
  // group holding a finished card, and an open group holding one open and
  // two finished.
  const finishing = (closedMore = 0) => {
    const card = (id, fields = {}) => ({kind: "card", id, title: `Card ${id}`, card_kind: "task", stands: "open", ...fields})
    const own = workspace.picture.find((item) => item.kind === "thread" && item.id === workspace.subject)
    const items = [
      {...own, closed_more: closedMore, open_more: 0},
      card("a"),
      card("b", {stands: "done"}),
      card("c", {stands: "dropped"}),
      card("d", {card_kind: "group", stands: "done"}),
      card("e", {stands: "done", inside: "d"}),
      card("g", {card_kind: "group"}),
      card("h", {inside: "g"}),
      card("i", {stands: "done", inside: "g"}),
      card("j", {stands: "done", inside: "g"})
    ]
    return board(foldAll(CARDS, items, bound(EMPTY, threadOf(workspace))))
  }

  test("the finished cards fold into one line, Finished · n, counting each finished card, those inside one and those not sent", () => {
    const view = finishing()
    assert.deepEqual(view.open.map((card) => card.id), ["a", "g"])
    assert.deepEqual(view.closed.map((card) => card.id), ["b", "c", "d"])
    // Three finished at the top, and the one inside the finished group.
    assert.equal(view.finished, 4)
    assert.equal(finishedCount(view.closed), 4)
    assert.equal(finishing(46).finished, 50)
    // Inside the open group, its two finished ones fold into a line of their own.
    const group = titled(view, "Card g")
    assert.equal(finishedCount(group.inside), 2)
    assert.equal(finishedCount(group.inside.filter((inner) => !inner.closed)), 0)

    // The Cards section draws the top line once, from the board's count;
    // an open card folds its own finished ones, a finished card draws all
    // inside it once its line is open.
    const thread = component("Thread")
    assert.equal([...thread.matchAll(/<Finished /g)].length, 1)
    assert.match(thread, /<Finished cards=\{view\.closed\} count=\{view\.finished\} more=\{view\.closedMore\} edits=\{edits\} setEdits=\{setEdits\} \/>/)
    assert.doesNotMatch(thread, /view\.closed\.map/)
    const item = component("CardItem")
    assert.match(item, /const inside = card\.closed \? card\.inside : card\.inside\.filter\(\(inner\) => !inner\.closed\);/)
    assert.match(item, /const finished = card\.closed \? \[\] : card\.inside\.filter\(\(inner\) => inner\.closed\);/)
    assert.match(item, /<Finished cards=\{finished\} count=\{finishedCount\(finished\)\} edits=\{edits\} setEdits=\{setEdits\} \/>/)
    // The line: its count and the titles, and Show, which opens it.
    const line = component("Finished")
    assert.match(line, /if \(count === 0\) return null;/)
    assert.match(line, /<b className="tabular">Finished · \{count\}<\/b>/)
    assert.match(line, /\{cards\.map\(\(card\) => card\.title\)\.join\(", "\)\}/)
    assert.match(line, /onClick=\{\(\) => setShown\(!shown\)\}>\s*\{shown \? "Hide" : "Show"\}/)
    assert.match(line, /\{shown && \(/)
  })

  test("finished cards the stream did not send are said: under the open line, and at once when none was sent to show", () => {
    // Only closed_more: the line counts them, and nothing is drawn to show.
    const none = board(foldAll(CARDS, [{kind: "thread", id: workspace.subject, title: "Move the blog", closed_more: 3}], bound(EMPTY, threadOf(workspace))))
    assert.deepEqual([none.closed, none.finished, none.closedMore], [[], 3, 3])
    const line = component("Finished")
    assert.match(line, /\{cards\.length > 0 && \(\s*<button/)
    assert.match(line, /\{more > 0 && \(shown \|\| cards\.length === 0\) && <p className="more">\{more\} more finished<\/p>\}/)
  })

  test("a finished card draws no Dismiss and no Edit", () => {
    const view = finishing()
    // Each finished card's acts are drawn under !card.closed alone, and no
    // other button of a card sends an act.
    assert.ok(view.closed.every((card) => card.closed))
    const item = component("CardItem")
    assert.equal([...item.matchAll(/dismissCard\(/g)].length, 1)
    assert.equal([...item.matchAll(/<footer /g)].length, 1)
    assert.match(item, /\{!card\.closed && \(\s*<footer className="acts">\s*\{!open && \(/)
  })

  test("a refused card act is said where it was tapped, in words for each class the wire carries, a count held among them", async () => {
    const card = board(pictured(daily)).open[0]
    const {cyfr, answers} = shell()
    const said = (answer) => {
      answers.card.push(answer)
      return dismissCard(cyfr, card)
    }
    assert.equal(await said({outcome: "refused", reason: "rate_limited", at: 0}), "Too many at once: try again in a minute")
    assert.equal(await said({outcome: "refused", reason: "not_found", at: 0}), "This card is gone")
    // A class the canvas has no words for still says the act was not sent.
    assert.equal(await said({outcome: "refused", reason: "a_later_class", at: 0}), "Not sent")
    assert.equal(await said({outcome: "refused"}), "Not sent")
    // The words are said in the card's footer, where Dismiss and Send are.
    assert.match(component("CardItem"), /\{said !== null && <span className="reason bad">\{said\}<\/span>\}\s*<\/footer>/)
  })

  test("a job's time of another day says its day, in the person's zone", (t) => {
    t.mock.timers.enable({apis: ["Date"], now: Date.parse("2026-12-06T02:00:00Z")})
    const job = workspace.picture.find((item) => item.kind === "job" && item.card === null)
    const asked = (zone, at) =>
      board(pictured(workspace, workspace.picture.map((item) => (item === job ? {...item, asked_at: at} : item)), bound(zoned(zone), threadOf(workspace)))).jobs[0].asked
    const day = (iso, timeZone) => new Date(iso).toLocaleDateString(undefined, {day: "numeric", month: "short", timeZone})
    const time = (iso, timeZone) => new Date(iso).toLocaleTimeString(undefined, {hour: "2-digit", minute: "2-digit", timeZone})
    assert.equal(asked("UTC", "2026-12-06T01:00:00Z"), time("2026-12-06T01:00:00Z", "UTC"))
    // 13:00 on the 5th in UTC, yesterday there, is 01:00 today twelve hours west of Greenwich.
    assert.equal(asked("UTC", "2026-12-05T13:00:00Z"), `${day("2026-12-05T13:00:00Z", "UTC")} ${time("2026-12-05T13:00:00Z", "UTC")}`)
    assert.equal(asked("Etc/GMT+12", "2026-12-05T13:00:00Z"), time("2026-12-05T13:00:00Z", "Etc/GMT+12"))
  })

  test("the Cards heading counts the open cards as the stream does: a group and each card inside it, and those not sent", () => {
    const own = board(pictured(workspace))
    // The group "Ship the site" and its open task are two; the closed task is none.
    const openItems = workspace.picture.filter((item) => item.kind === "card" && item.stands === "open")
    assert.equal(own.openCount, openItems.length)
    assert.equal(own.openCount, 6)
    assert.ok(own.open.length < own.openCount)
    const day = board(pictured(daily))
    assert.equal(day.openCount, daily.picture.filter((item) => item.kind === "card" && item.stands === "open").length + 30)
    assert.match(page(), /count=\{known \? `\$\{view\.openCount\} open` : undefined\}/)
  })

  test("who is at work shows on a workspace thread's canvas and on each workspace thread's summary on the daily thread's", () => {
    const own = board(pictured(workspace))
    assert.equal(atWork(own.atWork), "Ada at work")
    const [summary] = board(pictured(daily)).threads
    assert.equal(atWork(summary.atWork), "Ada at work")
    assert.equal(atWork(["Ada", "Lin"]), "Ada, Lin at work")
    assert.equal(atWork([]), "")
    // The heading of a workspace thread's canvas and the summary's row each say it.
    assert.match(page(), /const said = \[view\.status, view\.count, atWork\(view\.atWork\)\];/)
    assert.match(page(), /const said = \[thread\.count, atWork\(thread\.atWork\)\];/)
    assert.match(page(), /<p>\{said\.filter\(Boolean\)\.join\(" · "\)\}<\/p>/)
    assert.match(page(), /<span className="muted">\{said\.filter\(Boolean\)\.join\(" · "\)\}<\/span>/)
  })

  test("a fresh picture after a reset replaces what is drawn: a file it no longer names is gone", async () => {
    const page = contract()
    await settle()
    const tell = (picture) => {
      page.tell(CARDS, "resync")
      for (const item of picture) page.tell(CARDS, CARDS, item, item.revision)
      page.tell(CARDS, "snapshot")
    }
    tell(workspace.picture)
    const firstFile = workspace.picture.find((item) => item.kind === "file")
    assert.ok(page.state().cards.has(firstFile.id))

    // The stream sent a reset; the SDK's fresh picture, older revisions and all, names one file fewer.
    tell(workspace.picture.filter((item) => item !== firstFile))
    assert.equal(page.state().cards.has(firstFile.id), false)
    assert.equal(page.state().cards.size, workspace.picture.length - 1)
    page.stop()
  })

  test("the canvas still draws its runs and schedules, on the daily thread and on a workspace thread", async () => {
    for (const binding of [daily, workspace]) {
      const page = started(threadOf(binding))
      await settle()
      for (const open of page.opens) open.accept()
      for (const item of binding.picture) page.latest(CARDS).send(item)
      page.latest("runs.changes").send(failed("a", {origin: "schedule", retryable: true}))
      page.latest("schedules.changes").send({kind: "changed", schedule_id: "sch_1", name: "Morning", status: "active"})
      await settle()
      assert.deepEqual(page.state().thread, threadOf(binding))
      assert.deepEqual(recentRows(page.state(), 8).rows.map((row) => [row.id, row.starter]), [["a", "by a schedule"]])
      assert.deepEqual(scheduleRows(page.state(), new Date()).map((schedule) => schedule.name), ["Morning"])
      page.stop()
    }
  })
})

describe("nothing is pressed or written but by the page's own handlers", () => {
  test("no stream event and no word of the shell writes the preferences, opens, acts on a card, shows a file or goes anywhere", async () => {
    const page = started({kind: "workspace", id: workspace.subject, title: "Move the blog"})
    await settle()
    for (const open of page.opens) open.accept()
    for (const item of workspace.picture) page.latest(CARDS).send(item)
    page.latest("schedules.changes").send({kind: "changed", schedule_id: "sch_1", name: "Morning", status: "active"})
    page.latest("schedules.changes").send({kind: "changed", schedule_id: "sch_2", name: "Evening", status: "paused"})
    page.latest("runs.changes").send(failedFor("a", "r:local.openai:2.0.0", "setup_required", "needs_setup"))
    page.latest("schedule_runs.changes").send({kind: "failed", schedule_id: "sch_1", occurrence_id: "o1", reason: {class: "timeout", cause: "timed_out"}})
    page.calls.covered([{x: 0, y: 0, width: 10, height: 10}])
    page.calls.posture("hand")
    page.calls.canvas({prefs: {document: {widgets: {runs: {on: false}}, canvas: {}}, revision: 4}})
    await settle()
    assert.deepEqual(hidden(page.state()), ["runs"])
    assert.equal(page.state().runs.length, 1)
    assert.equal(page.state().cards.size, workspace.picture.length)
    const said = [page.calls.prefs, page.calls.open, page.calls.settings, page.calls.card, page.calls.show]
    assert.deepEqual(said, [[], [], [], [], []])
    page.stop()
  })

  test("the page calls the SDK only from a tap's handler, and the model presses and writes only in the handlers' calls", () => {
    const taps = [
      ...page().matchAll(
        /(showWidget|askAqua|showRun|answerCard|chooseCard|dismissCard|saveEdit|showFile|showThread|openLink)\(cyfr/g
      )
    ]
    assert.equal(taps.length, 11)
    // An answer's send goes through the form's `send`, which holds the
    // form while it is on its way.
    for (const tap of taps) assert.match(page().slice(0, tap.index), /onClick=\{\(\) => (\(atOnce \? )?(send\(\(\) => )?$/)
    assert.doesNotMatch(page(), /cyfr\.(press|prefs|open|settings|grant|card|show)\(/)

    let outside = model()
    for (const handler of ["showWidget", "sendCard"]) {
      const without = outside.replace(new RegExp(`^(export )?async function ${handler}\\([\\s\\S]*?^\\}$`, "m"), "")
      assert.notEqual(without, outside, handler)
      outside = without
    }
    assert.doesNotMatch(outside, /\.(press|prefs|card)\(/)
  })
})

describe("on the SDK itself", () => {
  // A canvas page's SDK, opened as the shell opens one: the fixture's
  // canvas block and `heard`, every message the page posts the shell. Its
  // streams wait to be shown, so no connection opens.
  async function opened() {
    const [{frame, reply}] = fixture.canvas.handshake.valid
    const win = {location: {pathname: "/"}, parent: {}}
    const socketFn = () => assert.fail("the canvas connected before it was shown")
    const {api, onWindowMessage} = createClient({win, socketFn, base: "https://cyfr.test/"})
    const channel = new MessageChannel()
    const heard = []
    channel.port1.onmessage = (event) => heard.push(event.data)
    onWindowMessage({source: win.parent, data: {v: 1, type: HANDSHAKE, frame}, ports: [channel.port2]})
    channel.port1.postMessage(toFrameMessage("canvas", frame, reply.canvas))
    channel.port1.postMessage({v: 1, type: CREDENTIAL, frame, credential: reply.credential})
    await eventually(() => api.canvas !== null)
    const tell = (verb, args) => channel.port1.postMessage(toFrameMessage(verb, frame, args))
    return {api, heard, tell, frame, document: reply.canvas.prefs.document, close: () => channel.port1.close()}
  }

  const verbs = (heard, verb) => heard.filter((message) => message.verb === verb).map((message) => message.args)

  test("the open's document hides its sections, and a stale write's answer is the document the page then shows", async () => {
    const shell = await opened()
    try {
      const states = []
      const stop = start(shell.api, (state) => states.push(state))
      await eventually(() => states.length > 0)
      // The open's document hides each of this canvas's widgets it says
      // on: false, and nothing for a widget this canvas does not have.
      assert.deepEqual(hidden(states.at(-1)), WIDGETS.filter((widget) => shell.document.widgets[widget]?.on === false))

      const write = showWidget(shell.api, "runs", false)
      await eventually(() => verbs(shell.heard, "prefs").length === 1)
      const current = {widgets: {attention: {on: false}, schedules: {on: false}}, canvas: {}}
      shell.tell("prefs", {call: 1, outcome: "stale", document: current, revision: 7})
      assert.deepEqual(await write, {outcome: "stale", document: current, revision: 7})
      await eventually(() => hidden(states.at(-1)).length === 2)
      assert.deepEqual(hidden(states.at(-1)), ["attention", "schedules"])
      await new Promise((resolve) => setTimeout(resolve, 20)) // sleep-ok: a second write would be posted at once; 20 ms shows none followed
      assert.deepEqual(verbs(shell.heard, "prefs"), [{document: {widgets: {runs: {on: false}}}, call: 1}])

      // The person's next tap writes over it.
      const again = showWidget(shell.api, "runs", false)
      await eventually(() => verbs(shell.heard, "prefs").length === 2)
      const saved = {widgets: {attention: {on: false}, schedules: {on: false}, runs: {on: false}}, canvas: {}}
      shell.tell("prefs", {call: 2, outcome: "saved", document: saved, revision: 8})
      assert.deepEqual(await again, {outcome: "saved", document: saved, revision: 8})
      await eventually(() => hidden(states.at(-1)).length === 3)
      stop()
    } finally {
      shell.close()
    }
  })
})

// The shared thread of the wire's vector: a canvas's open on a chat of
// several people, which carries no preferences.
const SHARED = fixture.shared.handshake.valid[0]

describe("a workspace thread", () => {
  test("says that the failures and runs it lists are the whole CYFR's, not the workspace's", () => {
    const {scope} = canvasModel
    assert.equal(scope({kind: "workspace", id: "t", title: "T"}), "Your recent runs, in every workspace")
    assert.equal(scope({kind: "daily", id: "daily", title: ""}), null)
    assert.equal(scope(null), null)
    for (const section of ["Attention", "Runs"]) assert.match(component(section), /<Scope state=\{state\} \/>/, section)
  })
})

describe("a shared thread", () => {
  test("its open, through the SDK, binds the canvas to the chat, whose heading names its title and how it stands, and no section is hidden by preferences it was not given", async () => {
    const {frame, reply} = SHARED
    assert.equal(reply.canvas.thread.kind, "shared")
    assert.equal(reply.canvas.prefs, undefined)
    const win = {location: {pathname: "/"}, parent: {}}
    const socketFn = () => assert.fail("the canvas connected before it was shown")
    const {api, onWindowMessage} = createClient({win, socketFn, base: "https://cyfr.test/"})
    const channel = new MessageChannel()
    try {
      onWindowMessage({source: win.parent, data: {v: 1, type: HANDSHAKE, frame}, ports: [channel.port2]})
      channel.port1.postMessage(toFrameMessage("canvas", frame, reply.canvas))
      channel.port1.postMessage({v: 1, type: CREDENTIAL, frame, credential: reply.credential})
      await eventually(() => api.canvas !== null)
      const states = []
      const stop = start(api, (state) => states.push(state))
      await eventually(() => states.length > 0)
      assert.deepEqual(states.at(-1).thread, reply.canvas.thread)
      assert.deepEqual(hidden(states.at(-1)), [])
      stop()
    } finally {
      channel.port1.close()
    }

    // Its picture: the vector's cards under the chat's own item.
    const thread = reply.canvas.thread
    const items = workspace.picture.map((it) => (it.kind === "thread" ? {...it, id: thread.id, title: thread.title, at_work: []} : it))
    const view = board(pictured(workspace, items, bound(EMPTY, thread)))
    const own = board(pictured(workspace))
    assert.equal(view.title, thread.title)
    assert.deepEqual([view.status, view.count, view.atWork], [own.status, own.count, []])
    assert.deepEqual(view.open.map((card) => card.title), own.open.map((card) => card.title))
    assert.equal(board(bound(EMPTY, thread)).title, thread.title)
    assert.match(component("Heading"), /if \(state\.thread\?\.kind === "workspace" \|\| state\.thread\?\.kind === "shared"\) \{\s*const view = board\(state\);/)
  })

  test("draws the chat's heading and its cards alone, none of the person's own runs or schedules", () => {
    assert.match(
      page(),
      /if \(state\.thread\?\.kind === "shared"\) \{\s*return \(\s*<main className="stacked">\s*<Heading state=\{state\} \/>\s*<Thread state=\{state\} \/>\s*<\/main>\s*\);\s*\}/
    )
  })

  test("an empty board there says to ask Aqua for a card, as no card is added by hand and no Aqua writes one unasked", () => {
    assert.match(component("Nothing"), /<p>\{emptyWords\(state\.thread\)\}<\/p>\s*\{state\.thread\?\.kind !== "shared" && \(/)
    assert.doesNotMatch(page(), /Aqua writes them here as you talk/)
    assert.equal(canvasModel.emptyWords(bound(EMPTY, SHARED.reply.canvas.thread).thread), "No cards yet. Ask your Aqua to add one.")
    // A thread of the person's own says where its cards come from.
    assert.equal(canvasModel.emptyWords({kind: "workspace", id: "t", title: "T"}), "Nothing here yet. Ask Aqua for something and its cards show here.")
    assert.equal(canvasModel.emptyWords({kind: "daily", id: "daily", title: ""}), "Nothing here yet. Ask Aqua for something and its cards show here.")
  })
})

describe("a change's base", () => {
  const item = () => ({...workspace.picture.find((it) => it.kind === "card" && it.title === "Write the pages"), revision: 1})
  const at = (...items) => titled(board(pictured(workspace, [...workspace.picture.filter((it) => it.id !== items[0].id), ...items])), items.at(-1).title)
  // The ids of the open cards Thread draws, as it counts them.
  const openIds = (picture) => {
    const open = (cards) => cards.filter((c) => !c.closed).flatMap((c) => [c.id, ...open(c.inside)])
    return open(board(pictured(workspace, picture)).open)
  }

  test("an Edit begun on revision 1 saves with base 1 after revision 2 arrived; a stale answer keeps it open on the person's words, now on revision 2, to save again or cancel", async () => {
    const card = item()
    const later = {...card, text: "Four pages, not three", revision: 2}
    const {cyfr, calls, answers} = shell()
    const edit = openEdit(at(card))
    assert.equal(edit.base, 1)
    assert.equal(at(card, later).text, "Four pages, not three")
    const values = {title: "Write the four pages", text: card.text}
    answers.card.push({outcome: "refused", reason: "stale", at: 0, revision: 2}, {outcome: "accepted"})
    // Nothing to say where the person pressed: the Edit's own line says it.
    assert.equal(await saveEdit(cyfr, edit, values), undefined)
    assert.deepEqual(calls.card, [[{card: card.id, act: "change", set: {title: "Write the four pages"}, base: 1}]])
    // Told, the person saves again over revision 2.
    assert.equal(edit.base, 2)
    assert.equal(canvasModel.editNote(edit, at(card, later)), canvasModel.UNSAVED)
    assert.equal(canvasModel.UNSAVED, "Not saved: this card changed while you were typing; it now reads as shown above. Save again to replace it with your words.")
    // What saving again replaces stands above the person's words.
    assert.deepEqual(canvasModel.standing(edit, at(card, later)), {title: "Write the pages", text: "Four pages, not three"})
    assert.equal(canvasModel.standing(edit, at(card)), null)
    assert.equal(await saveEdit(cyfr, edit, values), null)
    assert.deepEqual(calls.card[1], [{card: card.id, act: "change", set: {title: "Write the four pages"}, base: 2}])
  })

  test("a Save refused stale before the card as it now stands is drawn offers no second Save until it is, and says the card is on its way", async () => {
    const card = item()
    const later = {...card, text: "Four pages, not three", revision: 2}
    const {cyfr, answers} = shell()
    const edit = openEdit(at(card))
    answers.card.push({outcome: "refused", reason: "stale", at: 0, revision: 2})
    assert.equal(await saveEdit(cyfr, edit, {title: "Write the four pages", text: card.text}), undefined)
    // Revision 2 is not drawn yet: nothing stands above the words, and no Save.
    assert.equal(canvasModel.standing(edit, at(card)), null)
    assert.equal(canvasModel.saveable(edit, at(card)), false)
    assert.equal(canvasModel.editNote(edit, at(card)), canvasModel.COMING)
    assert.equal(canvasModel.COMING, "Not saved: this card changed while you were typing. The card as it now stands is on its way, and Save comes back once it is shown above.")
    // Drawn: it stands above the words, the line says a second Save replaces it, and Save is offered.
    assert.deepEqual(canvasModel.standing(edit, at(card, later)), {title: "Write the pages", text: "Four pages, not three"})
    assert.equal(canvasModel.editNote(edit, at(card, later)), canvasModel.UNSAVED)
    assert.equal(canvasModel.saveable(edit, at(card, later)), true)
    // The page offers Save only when saveable.
    const drawnItem = component("CardItem")
    assert.match(drawnItem, /\{saveable\(open\.edit, card\) && \(\s*<button\s*type="button"\s*className="chip main"\s*onClick=\{\(\) => saveEdit\(cyfr, open\.edit, open\.values, redraw\)\.then\(saved\)\}/)
    assert.doesNotMatch(drawnItem, /setSending|!sending/)
  })

  test("an Edit open while its card is moved into a group on another screen keeps the person's words where the card is drawn now, and says the card changed", () => {
    const note = workspace.picture.find((it) => it.kind === "card" && it.title === "Old addresses keep working")
    const group = workspace.picture.find((it) => it.kind === "card" && it.card_kind === "group")
    const before = titled(board(pictured(workspace)), note.title)
    let edits = canvasModel.beginEdit(new Map(), before)
    const {edit} = edits.get(note.id)
    assert.deepEqual(edits.get(note.id).values, {title: before.title, text: before.text})
    edits = canvasModel.keepWords(edits, edit, {title: "Old addresses still work", text: before.text})
    // Someone moves it into the group: a newer revision, drawn inside it.
    const view = board(pictured(workspace, [...workspace.picture.filter((it) => it.id !== note.id), {...note, inside: group.id, revision: 300}]))
    assert.ok(!view.open.some((c) => c.id === note.id))
    const moved = view.open.find((c) => c.id === group.id).inside.find((c) => c.id === note.id)
    const found = edits.get(moved.id)
    assert.deepEqual(found.values, {title: "Old addresses still work", text: before.text})
    assert.equal(canvasModel.editNote(found.edit, moved), canvasModel.CHANGED)
    assert.equal(canvasModel.CHANGED, "This card changed while you were typing; it now reads as shown above. Your words stay here until you save or cancel.")
    assert.equal(canvasModel.editNote(found.edit, before), null)
    const drawnItem = component("CardItem")
    assert.match(drawnItem, /\{editNote\(open\.edit, card\) && <p className="reason">\{editNote\(open\.edit, card\)\}<\/p>\}/)
    // The card as it stands now is drawn above the person's words.
    assert.deepEqual(canvasModel.standing(found.edit, moved), {title: before.title, text: before.text})
    assert.match(drawnItem, /const now = open && standing\(open\.edit, card\);/)
    assert.match(drawnItem, /<div className="edit">\s*\{now && \(\s*<p className="muted">\s*Now on the card: <b>\{now\.title\}<\/b>\s*\{now\.text && ` · \$\{now\.text\}`\}\s*<\/p>\s*\)\}\s*<input/)
    // Cancel lets the words go.
    assert.equal(canvasModel.endEdit(edits, edit).get(moved.id), undefined)
  })

  test("a Save pending while its card is moved is the Edit drawn where the card is now, offers no second Save, and once accepted closes it there", async () => {
    const note = workspace.picture.find((it) => it.kind === "card" && it.title === "Old addresses keep working")
    const group = workspace.picture.find((it) => it.kind === "card" && it.card_kind === "group")
    const {cyfr, calls} = shell()
    let edits = canvasModel.beginEdit(new Map(), titled(board(pictured(workspace)), note.title))
    const {edit} = edits.get(note.id)
    edits = canvasModel.keepWords(edits, edit, {title: "Old addresses still work", text: edit.read.text})
    let answer
    cyfr.card = (acts) => {
      calls.card.push(acts)
      return new Promise((resolve) => (answer = resolve))
    }
    const saving = saveEdit(cyfr, edit, edits.get(note.id).values)
    // Moved into the group meanwhile: drawn inside it, its Edit there the one whose Save is on its way.
    const view = board(pictured(workspace, [...workspace.picture.filter((it) => it.id !== note.id), {...note, inside: group.id, revision: 300}]))
    const moved = view.open.find((c) => c.id === group.id).inside.find((c) => c.id === note.id)
    assert.equal(edits.get(moved.id).edit, edit)
    assert.equal(canvasModel.saveable(edit, moved), false)
    answer({outcome: "accepted"})
    assert.equal(await saving, null)
    assert.equal(calls.card.length, 1)
    // The accepted Save closes that Edit wherever its card is drawn by then;
    // a later Edit of the same card is not closed by it.
    assert.equal(canvasModel.endEdit(edits, edit).get(moved.id), undefined)
    const again = canvasModel.beginEdit(canvasModel.endEdit(edits, edit), moved)
    assert.equal(canvasModel.endEdit(again, edit), again)
    // Thread holds the Edits above the cards; a CardItem drawn again
    // elsewhere keeps none of its own.
    const thread = component("Thread")
    assert.match(thread, /const \[edits, setEdits\] = useState<Edits>\(\(\) => new Map\(\)\);/)
    assert.match(thread, /<CardItem key=\{card\.id\} card=\{card\} edits=\{edits\} setEdits=\{setEdits\} \/>/)
    const drawnItem = component("CardItem")
    assert.doesNotMatch(drawnItem, /useState<Edit/)
    assert.match(drawnItem, /const open = card\.closed \? null : \(edits\.get\(card\.id\) \?\? null\);/)
    assert.match(drawnItem, /const close = \(\) => open && setEdits\(\(held\) => endEdit\(held, open\.edit\)\);/)
    assert.match(drawnItem, /<CardItem key=\{inner\.id\} card=\{inner\} edits=\{edits\} setEdits=\{setEdits\} \/>/)
  })

  test("an Edit whose card is finished, dismissed or deleted on another screen stays with the person's words to copy and says why, with no Save", () => {
    const card = item()
    let edits = canvasModel.beginEdit(new Map(), at(card))
    edits = canvasModel.keepWords(edits, edits.get(card.id).edit, {title: "Write the four pages", text: card.text})
    const others = workspace.picture.filter((it) => it.id !== card.id)
    // Still open: nothing is left.
    assert.deepEqual(canvasModel.leftEdits(edits, openIds([...others, card])), [])
    // Finished: no longer drawn open.
    const [finished] = canvasModel.leftEdits(edits, openIds([...others, {...card, revision: 2, stands: "done"}]))
    assert.deepEqual(finished.values, {title: "Write the four pages", text: card.text})
    // Dismissed or deleted: gone from the picture.
    assert.equal(canvasModel.leftEdits(edits, openIds(others)).length, 1)
    assert.equal(canvasModel.GONE, "This card was finished or removed, so your change can't be saved to it. Your words stay here to copy.")
    // Thread draws each one with the words, GONE and Close, and no Save.
    const thread = component("Thread")
    assert.match(thread, /const drawn = \(cards: CardView\[\]\): string\[\] => cards\.filter\(\(card\) => !card\.closed\)\.flatMap\(\(card\) => \[card\.id, \.\.\.drawn\(card\.inside\)\]\);\s*const gone = leftEdits\(edits, drawn\(view\.open\)\);/)
    assert.match(thread, /\{gone\.map\(\(open\) => \(\s*<LeftEdit key=\{open\.edit\.card\} open=\{open\} close=\{\(\) => setEdits\(\(held\) => endEdit\(held, open\.edit\)\)\} \/>/)
    const left = component("LeftEdit")
    assert.match(left, /<input aria-label="Title" readOnly value=\{open\.values\.title\} \/>/)
    assert.match(left, /<textarea aria-label="Text" rows=\{3\} readOnly value=\{open\.values\.text\} \/>/)
    assert.match(left, /<p className="reason">\{GONE\}<\/p>/)
    assert.doesNotMatch(left, /Save/)
  })
})

describe("a card's links", () => {
  const TEXT = "Tickets at (https://ferry.example/book?day=fri), the plan at https://cyfr.example/visit/shr_trip? " +
    "Not javascript:alert(1), not www.ferry.example, not https://ada@ferry.example/ and not ferry.example/https://x"

  test("draw each link the SDK found where it placed it, and the words around it as text", () => {
    // cyfr.links(TEXT) as the SDK answers it: each link with its place.
    const found = [{url: "https://ferry.example/book?day=fri", start: 12, end: 46}, {url: "https://cyfr.example/visit/shr_trip", start: 61, end: 96}]
    const pieces = prose(TEXT, found)
    assert.deepEqual(pieces.filter((piece) => "link" in piece).map((piece) => piece.link), found.map((link) => link.url))
    assert.equal(pieces.map((piece) => piece.link ?? piece.text).join(""), TEXT)
  })

  test("a link's press asks CYFR to open it with the card, the revision drawn and the address, and says what opened nothing", async () => {
    const item = {...workspace.picture.find((it) => it.kind === "card" && it.title === "Write the pages"), text: TEXT, revision: 7}
    const card = titled(board(pictured(workspace, [...workspace.picture.filter((it) => it.id !== item.id), item])), "Write the pages")
    const {cyfr, calls, answers} = shell()
    assert.equal(await openLink(cyfr, card, "https://ferry.example/book?day=fri"), null)
    answers.openLink.push({outcome: "refused", reason: "not_found"}, {outcome: "cancelled"})
    assert.equal(canvasModel.linkWords(await openLink(cyfr, card, "https://cyfr.example/visit/shr_trip"), card), canvasModel.LINK_REFUSED)
    assert.equal(canvasModel.linkWords(await openLink(cyfr, card, "https://ferry.example/book?day=fri"), card), LINK_NOT_OPENED)
    assert.deepEqual(calls.openLink, [
      [item.id, 7, "https://ferry.example/book?day=fri"],
      [item.id, 7, "https://cyfr.example/visit/shr_trip"],
      [item.id, 7, "https://ferry.example/book?day=fri"]
    ])
    const drawn = component("Prose")
    assert.match(drawn, /prose\(card\.text, cyfr\.links\(card\.text\)\)/)
    assert.match(drawn, /<button key=\{index\} className="link" onClick=\{\(\) => openLink\(cyfr, card, piece\.link\)\.then\(say\)\}>/)
    assert.match(component("CardItem"), /\{card\.text && <Prose card=\{card\} \/>\}/)
    assert.doesNotMatch(page(), /<p className="text">\{card\.text\}<\/p>/)
  })
  test("a link CYFR did not open says what is true: the card changed since it was drawn, or the link, still on it, is not one a card opens", async () => {
    const item = {...workspace.picture.find((it) => it.kind === "card" && it.title === "Write the pages"), text: TEXT, revision: 7}
    const note = titled(board(pictured(workspace, [...workspace.picture.filter((it) => it.id !== item.id), item])), "Write the pages")
    const {cyfr, answers} = shell()
    answers.openLink.push({outcome: "refused", reason: "not_found"}, {outcome: "refused", reason: "not_found"})
    // A visit address still on the card at the revision the page holds.
    assert.equal(canvasModel.linkWords(await openLink(cyfr, note, "https://cyfr.example/visit/shr_trip"), note), canvasModel.LINK_REFUSED)
    // A card the page holds newer by the time the answer came.
    const missed = await openLink(cyfr, note, "https://cyfr.example/visit/shr_trip")
    assert.equal(canvasModel.linkWords(missed, {...note, revision: note.revision + 1}), LINK_GONE)
    assert.equal(canvasModel.LINK_REFUSED, "This link can't be opened from a card")
    assert.equal(LINK_GONE, "This card just changed: press the link again if it is still there")
  })
  test("a link refused before the card's newer picture is drawn says the card changed once that picture is drawn, with no second press", async () => {
    const item = {...workspace.picture.find((it) => it.kind === "card" && it.title === "Write the pages"), text: TEXT, revision: 7}
    const at = (it) => titled(board(pictured(workspace, [...workspace.picture.filter((other) => other.id !== item.id), it])), it.title)
    const note = at(item)
    const {cyfr, calls, answers} = shell()
    // A title-only change made revision 8; the page still draws 7 when CYFR's refusal comes.
    answers.openLink.push({outcome: "refused", reason: "not_found"})
    const missed = await openLink(cyfr, note, "https://ferry.example/book?day=fri")
    assert.deepEqual(missed, {revision: 7, refused: true})
    assert.equal(canvasModel.linkWords(missed, note), canvasModel.LINK_REFUSED)
    // Revision 8 is drawn: the same press's line says the card changed.
    assert.equal(canvasModel.linkWords(missed, at({...item, title: "Write the four pages", revision: 8})), LINK_GONE)
    assert.equal(calls.openLink.length, 1)
    // The page reads the line against the card it draws, not as the answer came.
    const drawn = component("Prose")
    assert.match(drawn, /const \[missed, say\] = useSaid<Missed>\(\);/)
    assert.match(drawn, /\{missed !== null && <span className="reason bad"> \{linkWords\(missed, card\)\}<\/span>\}/)
    assert.doesNotMatch(drawn, /latest/)
  })
  test("a link is drawn exactly where the SDK placed it, with no search of the text: each address once, where it is", () => {
    const TWO = "see https://example.org/a and https://example.org"
    const placed = [{url: "https://example.org/a", start: 4, end: 25}, {url: "https://example.org", start: 30, end: 49}]
    assert.deepEqual(prose(TWO, placed), [{text: "see "}, {link: "https://example.org/a"}, {text: " and "}, {link: "https://example.org"}])
    // An address inside a word before the one the SDK found stays text.
    const INSIDE = "xhttps://example.org then https://example.org"
    assert.deepEqual(prose(INSIDE, [{url: "https://example.org", start: 26, end: 45}]), [{text: "xhttps://example.org then "}, {link: "https://example.org"}])
  })
})

describe("the desk's layout", () => {
  const columns = [{x: 32, width: 600}, {x: 654, width: 480}]

  test("a run's row rule names its element, so a running dot and a strip's running square keep their own size", () => {
    const css = readFileSync(new URL("src/index.css", VERSION), "utf8")
    // `run` is the row's class and the running status of a dot and a square.
    assert.match(page(), /<div className="run">\s*<Dot status=\{row\.status\} said=\{row\.reason\} \/>/)
    assert.match(css, /^div\.run \{\n  display: grid;/m)
    assert.doesNotMatch(css, /^\.run \{/m)
  })

  test("the page takes the whole width the canvas has", () => {
    const css = readFileSync(new URL("src/index.css", VERSION), "utf8")
    const main = css.match(/^main \{[^}]*\}/m)
    assert.ok(main, "the stylesheet sets no rule for main")
    assert.doesNotMatch(main[0], /max-width/)
    assert.doesNotMatch(css, /^(main|body|#root)[^{]*\{[^}]*max-width/m)
  })

  test("the page ends clear of the dock and Aqua's icon, which float over the screen's foot", () => {
    const css = readFileSync(new URL("src/index.css", VERSION), "utf8")
    endsClear(css, "main", 1)
    endsClear(css, "main\\.stacked", 1)
  })

  test("Needs attention stays in its own column while no window covers it there", () => {
    assert.equal(attentionColumn(columns, [], 80, 200), 0)
    // A window over the other column, or below it, leaves it.
    assert.equal(attentionColumn(columns, [{x: 700, y: 60, width: 300, height: 400}], 80, 200), 0)
    assert.equal(attentionColumn(columns, [{x: 40, y: 400, width: 300, height: 200}], 80, 200), 0)
  })

  test("moves to the first column no window covers, and else to the least covered", () => {
    assert.equal(attentionColumn(columns, [{x: 100, y: 50, width: 300, height: 300}], 80, 200), 1)
    assert.equal(
      attentionColumn(columns, [{x: 0, y: 0, width: 640, height: 900}, {x: 900, y: 100, width: 100, height: 50}], 80, 200),
      1
    )
    assert.equal(
      attentionColumn(columns, [{x: 0, y: 0, width: 100, height: 900}, {x: 650, y: 0, width: 500, height: 900}], 80, 200),
      0
    )
    assert.equal(attentionColumn([], [], 0, 0), 0)
  })
})

describe("the page's look", () => {
  const css = () => readFileSync(new URL("src/index.css", VERSION), "utf8")
  // The roles' block, which opens the stylesheet, and all that follows it.
  const split = () => {
    const sheet = css()
    const from = sheet.indexOf(":root {")
    const to = sheet.indexOf("\n}\n", from)
    return {roles: sheet.slice(from, to), rest: sheet.slice(to)}
  }

  test("every colour is a role with a light and a dark value, switched by color-scheme on the root alone, and none is written in place", () => {
    const {roles, rest} = split()
    assert.match(roles, /^  color-scheme: light dark;$/m)
    const declared = [...roles.matchAll(/^  (--[\w-]+): (.*);$/gm)]
    const colours = declared.filter(([, name]) => name !== "--control")
    assert.equal(colours.length, 18)
    for (const [, name, value] of colours) assert.match(value, /^light-dark\((#[0-9a-f]{6}|rgb\([^)]*\)), (#[0-9a-f]{6}|rgb\([^)]*\))\)$/, name)
    assert.doesNotMatch(rest, /#[0-9a-fA-F]{3,8}\b|\brgba?\(|\bhsla?\(|color-scheme|prefers-color-scheme/)
    // Each colour used is a role the block declares.
    const names = new Set(declared.map(([, name]) => name))
    for (const [, name] of rest.matchAll(/var\((--[\w-]+)\)/g)) assert.ok(names.has(name) || name === "--inset", name)
  })

  test("lays its parts out in tracks that never grow past it, so a long line is cut and nothing stands off the screen", () => {
    const sheet = css()
    for (const rule of ["main", ".column", ".item"])
      assert.match(sheet, new RegExp(`^${rule.replace(".", "\\.")} \\{[^}]*grid-template-columns: minmax\\(0, 1fr\\);`, "m"), rule)
    // A heading of one long word wraps where it must.
    assert.match(sheet, /^\.today h1 \{[^}]*min-width: 0;[^}]*overflow-wrap: anywhere;/m)
    // A card's least width is never more than the page has.
    for (const [, least] of sheet.matchAll(/repeat\(auto-fill, minmax\((.*), 1fr\)\)/g)) assert.match(least, /^min\(\d+px, 100%\)$/)
  })

  test("text keeps one scale, 14px read, 13px secondary, 12px a label, the heading alone above it, and a control is at least 32px, 40px on the hand", () => {
    const sizes = new Set([...css().matchAll(/font-size: (\d+)px/g)].map(([, px]) => Number(px)))
    assert.deepEqual([...sizes].sort((a, b) => a - b), [12, 13, 14, 22])
    assert.match(css(), /^  --control: 32px;$/m)
    assert.match(css(), /main\.stacked \{\s*--control: 40px;/)
    assert.match(css(), /button\.chip \{\s*min-height: var\(--control\);/)
  })

  test("a run that ran to its end is drawn plain: only a failure, a stop and a run under way take a colour", () => {
    assert.doesNotMatch(css(), /\.(dot|strip i)\.ok/)
    for (const status of ["bad", "warn", "run"]) assert.match(css(), new RegExp(`\\.dot\\.${status} \\{`))
  })
})

describe("the manifest", () => {
  test("is a tincture by its block alone: no type key, at 0.15.6, the canvas's name", () => {
    const declared = manifest()
    assert.equal("type" in declared, false)
    assert.equal(declared.version, "0.15.6")
    assert.equal(declared.name, "canvas")
    assert.equal(declared.publisher, "local")
    assert.equal(typeof declared.tincture, "object")
  })

  test("reads the four streams, and the page's types call no press, grant, request or open of a tincture", () => {
    const {canvas: block} = manifest().tincture
    assert.deepEqual(block.data, STREAMS)
    assert.equal(block.chrome, "chrome.css")
    // The SDK's press, grant and request are not among those the page's
    // types let it call: a canvas asks for nothing.
    assert.doesNotMatch(model(), /\b(press|grant|request)\(|open\(ref|interface (Pressed|Decided)/)
    // It hears no list of tinctures and reads no status: the door to the
    // tinctures and the first steps are the shell's.
    assert.doesNotMatch(model(), /"installed"|system\.changes/)
  })

  test("declares the acts answer.words, dismiss and change.words, reading the cards, and no params", () => {
    const {canvas: block} = manifest().tincture
    assert.deepEqual(block.acts, ["answer.words", "dismiss", "change.words"])
    assert.ok(block.data.includes(CARDS))
    assert.equal("params" in block, false)
  })

  test("declares a widget for each section the person may hide, and no field of its own", () => {
    assert.deepEqual(WIDGETS, ["attention", "runs", "schedules"])
    assert.deepEqual(manifest().tincture.canvas.prefs, {widgets: Object.fromEntries(WIDGETS.map((widget) => [widget, {}]))})
  })
})

describe("the words", () => {
  test("the page defines none of CYFR's words and speaks of no bar: a section says what it holds", () => {
    assert.doesNotMatch(sources().join("\n"), /sealed|manifest declares|guarded call|top bar|First steps|Getting started/)
  })

  test("the page, its preview and its manifest say none of the old words for an entry, nor any a person never reads", () => {
    const bodies = [
      readFileSync(new URL("cyfr-manifest.json", VERSION), "utf8"),
      readFileSync(new URL("index.html", VERSION), "utf8"),
      readFileSync(new URL("public/media/preview-1.svg", VERSION), "utf8"),
      ...sources()
    ]
    for (const body of bodies) {
      assert.doesNotMatch(body, /\b(homes?|glass(es)?|hubs?|cells?|nodes?|doors?)\b/i)
      // A repository path (apps/cyfr/…) names a folder, not an entry.
      assert.doesNotMatch(body, /(?<![\w/])(apps?|components?|catalysts?|formulas?)(?![\w/])/i)
    }
  })
})

describe("every value is drawn as text", () => {
  test("a string as itself, a finite number as its digits, anything else as nothing", () => {
    assert.equal(text("a"), "a")
    assert.equal(text(42), "42")
    for (const value of [null, undefined, {a: 1}, ["x"], NaN, Infinity, true]) assert.equal(text(value), "")
  })

  test("no source of the page sets markup, and none reaches another origin", () => {
    const pages = files(new URL("src/", VERSION)).concat([new URL("index.html", VERSION)])
    assert.ok(pages.some((file) => file.pathname.endsWith("/Canvas.tsx")))
    for (const file of pages) {
      const body = readFileSync(file, "utf8")
      assert.doesNotMatch(body, /dangerouslySetInnerHTML|innerHTML|outerHTML|insertAdjacentHTML/, file.pathname)
      assert.doesNotMatch(body, /https?:\/\/|@import|url\(/, file.pathname)
    }
  })
})

describe("the package", () => {
  test("its dependencies are exactly the react template's, and its lockfile's root names the same", () => {
    const template = reactTemplatePackages()
    assert.ok(Object.keys(template.dependencies).includes("react"))
    const pkg = JSON.parse(readFileSync(new URL("package.json", VERSION), "utf8"))
    assert.deepEqual(pkg.dependencies, template.dependencies)
    assert.deepEqual(pkg.devDependencies, template.devDependencies)
    const lock = JSON.parse(readFileSync(new URL("package-lock.json", VERSION), "utf8"))
    assert.deepEqual(lock.packages[""].dependencies, template.dependencies)
    assert.deepEqual(lock.packages[""].devDependencies, template.devDependencies)
  })
})

// The files under a directory, recursively.
function files(dir) {
  return readdirSync(dir, {withFileTypes: true}).flatMap((entry) => {
    const url = new URL(entry.name + (entry.isDirectory() ? "/" : ""), dir)
    return entry.isDirectory() ? files(url) : [url]
  })
}

// `@react_packages` in Compendium.Scaffold, the react template's packages.
function reactTemplatePackages() {
  const source = readFileSync(SCAFFOLD, "utf8")
  const block = source.match(/^ {2}@react_packages %\{\n([\s\S]*?)^ {2}\}$/m)
  assert.ok(block, "Compendium.Scaffold names no @react_packages")
  const group = (name) => {
    const body = block[1].match(new RegExp(`"${name}" => %\\{([^}]*)\\}`))
    assert.ok(body, `@react_packages names no ${name}`)
    return Object.fromEntries([...body[1].matchAll(/"([^"]+)" => "([^"]+)"/g)].map((m) => [m[1], m[2]]))
  }
  return {dependencies: group("dependencies"), devDependencies: group("devDependencies")}
}
