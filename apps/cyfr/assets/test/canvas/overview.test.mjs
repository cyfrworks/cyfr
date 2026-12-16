// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The shipped overview (seed/entries/local/t/overview): its model,
// everything the page does apart from drawing, run here as the page runs it
// (Node strips its types), against a stand-in for window.cyfr; and what its
// sources hold. The canvas proof draws it and answers a question in it in a
// browser (tests/canvas-proof, overview_layout and overview_answer).

import assert from "node:assert/strict"
import {readFileSync, readdirSync} from "node:fs"
import {describe, test} from "node:test"

import {endsClear} from "./foot.mjs"
import {fixture} from "../sdk/support.mjs"

import {
  ATTENTION,
  BLANK,
  CARDS,
  EMPTY,
  SYSTEM,
  answerCard,
  bound,
  canvas,
  clearNote,
  fold,
  overview,
  resynced,
  snapshotted,
  start,
  status
} from "../../../../../seed/entries/local/t/overview/1.4.0/src/model.ts"
import * as model from "../../../../../seed/entries/local/t/overview/1.4.0/src/model.ts"

const VERSION = new URL("../../../../../seed/entries/local/t/overview/1.4.0/", import.meta.url)
const SCAFFOLD = new URL("../../../lib/compendium/scaffold.ex", import.meta.url)

const read = (path) => readFileSync(new URL(path, VERSION), "utf8")
const manifest = () => JSON.parse(read("cyfr-manifest.json"))
const page = () => read("src/Overview.tsx")

const settle = () => new Promise((resolve) => setImmediate(resolve))

// window.cyfr as the overview uses it: each stream open kept, opened or
// refused by the test; each card act kept, answered with the next of
// `answers`.
function sdk(thread = {kind: "workspace", id: THREAD, title: "Move the blog"}) {
  const opens = []
  const calls = {ready: 0, card: []}
  const answers = []
  const cyfr = {
    thread,
    on: () => () => {},
    stream(name, subject, onEvent) {
      return new Promise((resolve, reject) => {
        opens.push({
          name,
          subject,
          send: (event, data = null) => onEvent({id: null, event, data, revision: null}),
          refuse: reject,
          accept: () => resolve({state: "live", closed: new Promise(() => {}), close() {}})
        })
      })
    },
    card(acts) {
      calls.card.push(acts)
      return Promise.resolve(answers.shift() ?? {outcome: "accepted"})
    },
    ready() {
      calls.ready += 1
    }
  }
  return {cyfr, opens, calls, answers}
}

// The stream's vector (tests/fixtures/cards_stream.json), which the
// shipped canvas's and the kanban's tests read too: its workspace thread's
// binding, whose picture holds an open group holding an open task Ada is
// at work on and a task finished at 09:30, two waiting questions, a note,
// a card of a kind no piece knows, and a job of Lin's that names no card.
const vector = JSON.parse(readFileSync(new URL("../../../../../tests/fixtures/cards_stream.json", import.meta.url), "utf8"))
const {workspace} = vector.bindings
const THREAD = workspace.subject
const wire = (title) => workspace.picture.find((it) => it.kind === "card" && it.title === title)

// The overview is drawn at 09:45 on the vector's day, in UTC.
const NOW = Date.parse("2026-12-05T09:45:00Z")
const ZONE = "UTC"
// A time as the page says it, in the person's locale.
const at = (hhmm) => new Date(`2026-12-05T${hhmm}:00Z`).toLocaleTimeString(undefined, {hour: "2-digit", minute: "2-digit", timeZone: ZONE})

// What the vector does not carry, told after its picture at later
// revisions: the thread's own item counting a card of each window not
// sent, a task finished yesterday, a finished group holding two cards
// finished today (one by Kai's job), a question you answered, and Mira
// asked and not yet started.
const card = (id, revision, fields) => ({
  ...wire("Old addresses keep working"), id, revision, card_key: "", text: "", card_kind: "task", order: revision, ...fields
})
const job = (id, revision, fields) => ({
  kind: "job", id, revision, at: "2026-12-05T09:40:00Z", card: null, title: null, asked_at: null, delivered_at: null, ended_at: null, ...fields
})
const LATER = [
  {...workspace.picture.find((it) => it.kind === "thread"), revision: 300, open_more: 1, closed_more: 2},
  card("ov_yday", 301, {title: "Count the readers", mark: "done", stands: "done", closed_at: "2026-12-04T18:00:00Z"}),
  card("ov_group", 302, {card_key: "C9", title: "Retire the old host", card_kind: "group", mark: "done", stands: "done", closed_at: "2026-12-05T09:40:00Z"}),
  card("ov_in1", 303, {card_key: "C10", title: "Turn the old host off", mark: "done", stands: "done", inside: "ov_group", closed_at: "2026-12-05T09:38:00Z"}),
  card("ov_in2", 304, {card_key: "C11", title: "Keep its last backup", mark: "dropped", stands: "dropped", inside: "ov_group", closed_at: "2026-12-05T09:35:00Z"}),
  card("ov_asked", 305, {
    card_key: "C12", title: "Keep the comments?", card_kind: "question", mark: "done", stands: "done", closed_at: "2026-12-05T09:33:00Z",
    choices: ["Yes", "No"], answer: {picked: ["Yes"], words: null, at: "2026-12-05T09:32:00Z"}
  }),
  job("ov_kai", 306, {card: "ov_in1", member: "Kai", title: "Turn it off", status: "done", asked_at: "2026-12-05T09:29:00Z", delivered_at: "2026-12-05T09:30:00Z", ended_at: "2026-12-05T09:38:00Z"}),
  job("ov_mira", 307, {card: wire("Old addresses keep working").id, member: "Mira", status: "asked", asked_at: "2026-12-05T09:44:00Z"})
]
const STATUS = {kind: "changed", health: "ok", storage_used: 10, storage_cap: null, model_connected: true, crew_ready: 6, crew_total: 6, version: "0.6.0", update_available: false}

// The picture heard whole, as after an open: each item at its own
// revision, then its snapshot; the person's zone told; the status read.
const pictured = (items = workspace.picture, system = STATUS) => {
  const opened = canvas(bound(EMPTY, {kind: "workspace", id: THREAD, title: "Move the blog"}), {appearance: {time_zone: ZONE}})
  return status(snapshotted(items.reduce((held, it) => fold(held, it, it.revision), resynced(opened))), system)
}
const figure = (view, id) => view.figures.find((f) => f.id === id)
const keys = (cards) => cards.map((c) => [c.key, c.inside.map((i) => i.key)])

describe("the streams", () => {
  test("are the thread's cards, read by the vector's envelope, the status and what waits for the person, each opened once; ready() follows every open, a refused one among them", async () => {
    assert.equal(vector.stream, CARDS)
    assert.equal(vector.envelope.key, "id")
    assert.deepEqual(vector.envelope.reread, ["reset"])
    const state = pictured()
    assert.equal(fold(state, {id: THREAD, kind: "reset", revision: 900, at: "2026-12-05T10:00:00Z"}, 900), state)

    const opened = sdk()
    const states = []
    const stop = start(opened.cyfr, (s) => states.push(s))
    assert.deepEqual(opened.opens.map((o) => [o.name, o.subject]), [[CARDS, null], [SYSTEM, null], [ATTENTION, null]])
    opened.opens[0].accept()
    opened.opens[2].accept()
    await settle()
    assert.equal(opened.calls.ready, 0)
    opened.opens[1].accept()
    await settle()
    assert.equal(opened.calls.ready, 1)
    for (const it of workspace.picture) opened.opens[0].send(CARDS, it)
    opened.opens[0].send("snapshot")
    opened.opens[1].send(SYSTEM, STATUS)
    assert.equal(states.at(-1).told, true)
    assert.equal(overview(states.at(-1), NOW).title, "Move the blog")
    assert.equal(figure(overview(states.at(-1), NOW), "at_work").unit, "of 6 crew")
    // A status no longer granted says no crew size, and nothing else of it.
    opened.opens[1].send("denied")
    assert.equal(states.at(-1).system, null)
    assert.equal(figure(overview(states.at(-1), NOW), "at_work").unit, "")
    stop()

    const refused = sdk()
    const later = []
    start(refused.cyfr, (s) => later.push(s))
    refused.opens[0].refuse(new Error("This canvas may not read the thread's cards."))
    refused.opens[1].refuse(new Error("This canvas may not read how your CYFR stands."))
    refused.opens[2].refuse(new Error("This canvas may not read what waits for you."))
    await settle()
    assert.equal(refused.calls.ready, 1)
    assert.equal(later.at(-1).refusal, "This canvas may not read the thread's cards.")
    assert.equal(refused.opens.length, 3)
  })
})

// The shared thread of the wire's vector, as the SDK's tests read it: a
// canvas's open on a chat of several people.
const SHARED = fixture.shared.handshake.valid[0].reply.canvas.thread

describe("a shared thread", () => {
  test("is drawn under the chat's title, and the status its frame is refused leaves no crew size and says nothing of why", async () => {
    assert.equal(SHARED.kind, "shared")
    assert.deepEqual(bound(EMPTY, SHARED).thread, {kind: "shared", id: SHARED.id, title: SHARED.title})
    const opened = sdk(SHARED)
    const states = []
    const stop = start(opened.cyfr, (s) => states.push(s))
    assert.equal(overview(states.at(-1) ?? bound(EMPTY, SHARED), NOW).title, SHARED.title)
    opened.opens[0].accept()
    opened.opens[1].refuse(new Error("This canvas may not read how your CYFR stands."))
    opened.opens[2].refuse(new Error("This canvas may not read what waits for you."))
    await settle()
    assert.equal(opened.calls.ready, 1)
    for (const it of workspace.picture) opened.opens[0].send(CARDS, it.kind === "thread" ? {...it, id: SHARED.id, title: SHARED.title, at_work: []} : it)
    opened.opens[0].send("snapshot")
    const view = overview(states.at(-1), NOW)
    assert.equal(view.title, SHARED.title)
    assert.equal(states.at(-1).refusal, null)
    assert.equal(states.at(-1).system, null)
    assert.equal(figure(view, "at_work").unit, "")
    assert.deepEqual(keys(view.open), keys(overview(pictured(workspace.picture, null), NOW).open))
    stop()
  })

  test("an empty board there says to ask Aqua for a card, as no card is added by hand and no Aqua writes one unasked", () => {
    assert.match(page(), /\{empty && <p className="empty">\{emptyWords\(state\.thread\)\}<\/p>\}/)
    assert.doesNotMatch(page(), /Aqua writes them here as you talk/)
    assert.equal(model.emptyWords(bound(EMPTY, SHARED).thread), "No cards yet. Ask your Aqua to add one.")
    // A thread of the person's own keeps its words.
    assert.equal(model.emptyWords({kind: "workspace", id: "t", title: "T"}), "No cards yet. Aqua writes them here as you talk.")
    assert.equal(model.emptyWords({kind: "daily", id: "daily", title: ""}), "No cards yet. Aqua writes them here as you talk.")
  })
})

describe("the figures", () => {
  test("are six, in the drawing's order, read from the thread's cards and jobs and the crew's size", () => {
    const view = overview(pictured(), NOW)
    assert.deepEqual(view.figures.map((f) => [f.label, f.value, f.unit, f.detail]), [
      ["Waits for you", "–", "", "See the top bar"],
      ["Open", "4", "", "1 task · 1 note · 1 group · 1 card"],
      ["At work", "1", "of 6 crew", "Ada, 38 min"],
      ["Finished today", "1", "", `Last at ${at("09:30")}`],
      ["Tasks", "1", "of 2", "1 left, Ada has it"],
      ["Crew time today", "50", "min", "2 jobs · 2 members"]
    ])
    // The first is the top bar's count, not told here; it lights while
    // something waits there.
    assert.deepEqual(view.figures.filter((f) => f.lit).map((f) => f.id), [])
    // Open counts what the Open section lists: those that wait are under
    // Cards to answer.
    assert.equal(figure(view, "open").value, String(view.open.length + view.openMore))
    assert.equal(view.status, "Needs you")
  })

  test("the first is the number the top bar shows, whatever cards wait, and those are counted under a name of their own", async () => {
    const opened = sdk()
    const states = []
    const stop = start(opened.cyfr, (s) => states.push(s))
    const waits = () => {
      const f = figure(overview(states.at(-1), NOW), "waits")
      return [f.value, f.detail, f.lit, f.zero]
    }
    const asked = (id, kind = "question") => ({kind, id, label: "http wants a host", destination: {kind: "ref", ref: id}})
    const told = opened.opens[2]
    assert.equal(told.name, ATTENTION)
    for (const open of opened.opens) open.accept()
    await settle()

    told.send("resync")
    told.send(ATTENTION, asked("q1"))
    told.send(ATTENTION, asked("c1", "confirmation"))
    // What leads to a page is not in the bar's count: a run that failed.
    told.send(ATTENTION, {kind: "failed_run", id: "r1", label: "http", destination: {kind: "page", page: "executions"}})
    told.send("snapshot")
    assert.deepEqual(waits(), ["2", "Under “waiting” in the top bar", true, false])

    for (const it of workspace.picture) opened.opens[0].send(CARDS, it)
    opened.opens[0].send("snapshot")
    assert.deepEqual(waits(), ["2", "Under “waiting” in the top bar", true, false])
    assert.equal(overview(states.at(-1), NOW).waiting.length, 2)
    assert.match(page(), /Cards to answer <b className="tabular">\{view\.waiting\.length\}<\/b>/)
    assert.doesNotMatch(page(), /Waits for you/)

    told.send(ATTENTION, {kind: "removed", id: "q1", destination: null, outcome: "expired"})
    assert.equal(waits()[0], "1")
    // A fresh picture stands only once it is whole.
    told.send("resync")
    assert.equal(waits()[0], "1")
    told.send("snapshot")
    assert.deepEqual(waits(), ["0", "Nothing in the top bar", false, true])
    told.send(ATTENTION, asked("q2"))
    assert.equal(waits()[0], "1")
    // Where it may not read them, as in a shared thread, it claims no number.
    told.send("denied")
    assert.deepEqual(waits(), ["–", "See the top bar", false, true])
    stop()
  })

  test("count what finished today in the person's zone, the cards not sent among them", () => {
    const view = overview(pictured([...workspace.picture, ...LATER]), NOW)
    assert.deepEqual([figure(view, "open").value, figure(view, "open").detail], ["5", "1 task · 1 note · 1 group · 1 card · 1 more"])
    // C3, the group, the two inside it and the answered question; yesterday's
    // and the two not sent, which a workspace thread's binding sends the
    // newest of, are earlier.
    assert.deepEqual([figure(view, "finished").value, figure(view, "finished").detail], ["5", `Last at ${at("09:40")}`])
    assert.equal(view.earlierCount, 3)
    assert.deepEqual([figure(view, "crew_time").value, figure(view, "crew_time").detail], ["58", "3 jobs · 3 members"])

    // In Tokyo it is 18:45, and 18:00 UTC of the day before was 03:00 there
    // today: yesterday's card finished today.
    const tokyo = overview(canvas(pictured([...workspace.picture, ...LATER]), {appearance: {time_zone: "Asia/Tokyo"}}), NOW)
    assert.equal(figure(tokyo, "finished").value, "6")
  })

  test("on a thread with nothing say none of each, and no crew size until the status is read", () => {
    const own = {...workspace.picture.find((it) => it.kind === "thread"), status: "open", done: 0, of: 0, at_work: []}
    const view = overview(pictured([own], null), NOW)
    assert.deepEqual(view.figures.map((f) => [f.value, f.unit, f.detail, f.zero]), [
      ["–", "", "See the top bar", true],
      ["0", "", "Nothing open", true],
      ["0", "", "Nobody at work", true],
      ["0", "", "None yet today", true],
      ["0", "", "No tasks yet", true],
      ["0", "min", "No jobs today", true]
    ])
    assert.equal(view.status, "Working")
    assert.equal(view.unseen, null)
    assert.equal(view.lanes, null)
  })
})

describe("the cards", () => {
  test("that wait come first, the oldest first, and are not among the open ones", () => {
    const view = overview(pictured(), NOW)
    assert.deepEqual(view.waiting.map((c) => [c.key, c.asks, c.made, c.age]), [
      ["C4", "one", at("09:20"), "25 min"],
      ["C5", "many", at("09:22"), "23 min"]
    ])
    assert.deepEqual(view.open.map((c) => c.key), ["C1", "C2", "C6", "C7"])
  })

  test("open ones say their kind, what holds them, who is on them and since when, and how long they have been open", () => {
    const view = overview(pictured(), NOW)
    assert.deepEqual(view.open.map((c) => [c.title, c.kindWord, c.within, c.workers, c.since, c.age]), [
      ["Ship the site", "Group", "", [], "", "45 min"],
      ["Write the pages", "Task", "Ship the site", ["Ada"], at("09:07"), "40 min"],
      ["Old addresses keep working", "Note", "", [], "", "20 min"],
      ["Walk at noon", "Card", "", [], "", "19 min"]
    ])
    // A note is cleared in place; nothing else is.
    assert.deepEqual(view.open.filter((c) => c.clears).map((c) => c.key), ["C6"])
  })

  test("finished today are newest first, the cards inside a finished one under it, each by who finished it", () => {
    const view = overview(pictured([...workspace.picture, ...LATER]), NOW)
    assert.deepEqual(keys(view.today), [["C9", ["C10", "C11"]], ["C12", []], ["C3", []]])
    assert.deepEqual(keys(view.earlier), [["", []]])
    const rows = [...view.today, ...view.today[0].inside]
    assert.deepEqual(rows.map((c) => [c.key, c.by, c.closedAt, c.dropped, c.within]), [
      ["C9", "Aqua", at("09:40"), false, ""],
      ["C12", "You", at("09:33"), false, ""],
      ["C3", "Aqua", at("09:30"), false, "Ship the site"],
      ["C10", "Kai", at("09:38"), false, "Retire the old host"],
      ["C11", "Aqua", at("09:35"), true, "Retire the old host"]
    ])
    assert.equal(view.todayCount, 5)
    assert.equal(view.earlier[0].closedAt.endsWith(at("18:00")), true)
  })

  test("each finished card counts and is listed by its own day, under the card holding it only when both finished that day", () => {
    const own = {...workspace.picture.find((it) => it.kind === "thread"), revision: 300, done: 0, of: 0, at_work: []}
    // A group finished today holding a task finished yesterday.
    const group = card("span_g", 301, {card_key: "C20", title: "Retire the old host", card_kind: "group", mark: "done", stands: "done", closed_at: "2026-12-05T09:40:00Z"})
    const task = card("span_t", 302, {card_key: "C21", title: "Turn the old host off", mark: "done", stands: "done", inside: "span_g", closed_at: "2026-12-04T17:00:00Z"})
    const view = overview(pictured([own, group, task]), NOW)
    assert.deepEqual([view.todayCount, view.earlierCount], [1, 1])
    assert.equal(figure(view, "finished").value, "1")
    assert.deepEqual([keys(view.today), keys(view.earlier)], [[["C20", []]], [["C21", []]]])
    assert.equal(view.earlier[0].within, "Retire the old host")

    // A group finished yesterday holding a task finished today.
    const before = overview(pictured([own, {...group, closed_at: "2026-12-04T17:00:00Z"}, {...task, closed_at: "2026-12-05T09:40:00Z"}]), NOW)
    assert.deepEqual([before.todayCount, before.earlierCount], [1, 1])
    assert.deepEqual([figure(before, "finished").value, figure(before, "finished").detail], ["1", `Last at ${at("09:40")}`])
    assert.deepEqual([keys(before.today), keys(before.earlier)], [[["C21", []]], [["C20", []]]])
  })

  test("on the daily thread, those not sent finished today, the one day its binding sends", () => {
    const daily = vector.bindings.daily
    const own = {...daily.picture.find((it) => it.id === "daily"), revision: 900, closed_more: 4}
    const state = status(
      snapshotted([...daily.picture, own].reduce((held, it) => fold(held, it, it.revision), resynced(canvas(bound(EMPTY, {kind: "daily", id: "daily", title: "Today"}), {appearance: {time_zone: ZONE}})))),
      STATUS
    )
    const view = overview(state, Date.parse("2026-12-05T09:00:00Z"))
    assert.equal(view.todayCount, 1 + 4)
    assert.equal(view.earlierCount, 0)
  })
})

describe("the crew", () => {
  test("is the members seen in the thread's jobs, at work first, then asked, then free, each saying what they are on or did today", () => {
    const view = overview(pictured([...workspace.picture, ...LATER]), NOW)
    assert.deepEqual(view.crew.map((m) => [m.name, m.state, m.on, m.word, m.line]), [
      ["Ada", "at_work", "C2 Write the pages", "38 min", "1 job today"],
      ["Mira", "asked", "C6 Old addresses keep working", "Asked", "1 job today"],
      ["Kai", "free", "", "Free", `Free since ${at("09:38")} · 1 job today`],
      ["Lin", "free", "", "Free", `Free since ${at("09:14")} · 1 job today`]
    ])
    // Each member a colour of their own, the same in every section.
    assert.deepEqual(view.hues, {Ada: 0, Kai: 1, Lin: 2, Mira: 3})
    assert.deepEqual(view.crew.map((m) => m.hue), [0, 3, 1, 2])
    assert.deepEqual(view.lanes.lanes.map((l) => [l.name, l.hue]), [["Lin", 2], ["Ada", 0], ["Kai", 1]])
  })

  test("counts the crew members with no job in the thread, and never names them (X5)", () => {
    assert.equal(overview(pictured(), NOW).unseen, 6 - 2)
    assert.equal(overview(pictured(workspace.picture, {...STATUS, crew_total: 1}), NOW).unseen, 0)
    assert.equal(overview(pictured(workspace.picture, null), NOW).unseen, null)
  })
})

describe("today's lanes", () => {
  test("are one per member who worked today, in the order they began, a bar per job between the first ten-minute mark and now", () => {
    const view = overview(pictured(), NOW)
    assert.equal(view.lanes.from, at("09:00"))
    assert.deepEqual(view.lanes.ticks, [at("09:00"), at("09:11"), at("09:22"), at("09:33"), at("09:45")])
    assert.deepEqual(view.lanes.lanes.map((l) => [l.name, l.bars]), [
      ["Lin", [{left: 4.44, width: 26.67, live: false, said: `${at("09:02")} to ${at("09:14")}`}]],
      ["Ada", [{left: 15.56, width: 84.44, live: true, said: `${at("09:07")} to now`}]]
    ])
    assert.equal(view.lanes.lanes[1].said, `Ada: ${at("09:07")} to now`)
  })

  test("leave out a job of an earlier day and one not yet started, and are none with no job today", () => {
    const later = overview(pictured([...workspace.picture, ...LATER]), NOW)
    assert.deepEqual(later.lanes.lanes.map((l) => l.name), ["Lin", "Ada", "Kai"])
    const tomorrow = overview(pictured(), Date.parse("2026-12-06T12:00:00Z"))
    // Ada still at work: her job ran from midnight.
    assert.deepEqual(tomorrow.lanes.lanes.map((l) => [l.name, l.bars[0].left]), [["Ada", 0]])
    const ended = workspace.picture.filter((it) => !(it.kind === "job" && it.status === "at work"))
    assert.equal(overview(pictured(ended), Date.parse("2026-12-06T12:00:00Z")).lanes, null)
  })
})

describe("the acts", () => {
  test("a question is answered in place and a note cleared, each one act; a refused one is said in its words", async () => {
    const {cyfr, calls, answers} = sdk()
    const view = overview(pictured(), NOW)
    const [question] = view.waiting
    const note = view.open.find((c) => c.clears)
    assert.equal(await answerCard(cyfr, question, {picked: [1], words: " soon "}), null)
    assert.equal(await answerCard(cyfr, question, BLANK), "Pick a choice or write an answer first")
    assert.equal(await clearNote(cyfr, note), null)
    answers.push({outcome: "refused", reason: "rate_limited", at: 0})
    assert.equal(await clearNote(cyfr, note), "Too many at once: try again in a minute")
    answers.push({outcome: "refused", reason: "rate_limited", at: 0})
    assert.equal(await answerCard(cyfr, question, {picked: [0], words: ""}), "Too many at once: try again in a minute")
    // A card that is no note is never dismissed from here.
    assert.equal(await clearNote(cyfr, view.open.find((c) => c.kind === "task")), null)
    assert.deepEqual(calls.card, [
      [{card: question.id, act: "answer", question: wire("Where should it run?").question, picked: [1], words: "soon"}],
      [{card: note.id, act: "dismiss"}],
      [{card: note.id, act: "dismiss"}],
      [{card: question.id, act: "answer", question: wire("Where should it run?").question, picked: [0]}]
    ])
  })
})

describe("the manifest", () => {
  test("is the overview at 1.4.0, reading the cards, the status and what waits for the person, with an answer and a dismissal its only acts", () => {
    const m = manifest()
    assert.equal(m.name, "overview")
    assert.equal(m.version, "1.4.0")
    assert.equal(m.type, undefined)
    const block = m.tincture
    assert.deepEqual(Object.keys(block).sort(), ["build", "canvas", "entry", "icon", "tagline"])
    assert.deepEqual(Object.keys(block.canvas).sort(), ["acts", "data"])
    assert.deepEqual(block.canvas.data, [CARDS, SYSTEM, ATTENTION])
    assert.deepEqual(block.canvas.acts, ["answer.words", "dismiss"])
  })

  test("declares no feed, preference or params, and the page asks the SDK for nothing but its streams and its two acts", () => {
    const block = manifest().tincture
    for (const key of ["feeds", "prefs", "chrome", "widgets", "params"]) {
      assert.equal(block[key], undefined, key)
      assert.equal(block.canvas[key], undefined, key)
    }
    const sdkType = read("src/model.ts").match(/export interface Sdk \{([\s\S]*?)\n\}/)[1]
    assert.deepEqual([...sdkType.matchAll(/^ {2}(?:readonly )?(\w+)[(:]/gm)].map((m) => m[1]), ["on", "stream", "thread", "card", "ready"])
    assert.match(read("src/cyfr.d.ts"), /declare const cyfr: import\("\.\/model"\)\.Sdk;/)
    // The page calls the SDK at its start and in a press's handler, never
    // while it draws.
    const calls = [...page().matchAll(/(\w+)\(cyfr\b/g)].map((m) => m[1])
    assert.deepEqual([...new Set(calls)].sort(), ["answerCard", "clearNote", "start"])
    assert.doesNotMatch(read("src/model.ts") + page(), /\b(request|grant|press|settings)\(/)
  })
})

describe("the sources", () => {
  test("set no markup and reach no other origin", () => {
    const pages = files(new URL("src/", VERSION)).concat([new URL("index.html", VERSION)])
    assert.ok(pages.some((file) => file.pathname.endsWith("/Overview.tsx")))
    for (const file of pages) {
      const body = readFileSync(file, "utf8")
      assert.doesNotMatch(body, /dangerouslySetInnerHTML|innerHTML|outerHTML|insertAdjacentHTML/, file.pathname)
      assert.doesNotMatch(body, /https?:\/\/|@import|url\(/, file.pathname)
    }
  })

  test("say none of the words a person never reads", () => {
    for (const body of [read("cyfr-manifest.json"), read("index.html"), read("public/media/preview-1.svg"), ...files(new URL("src/", VERSION)).map((f) => readFileSync(f, "utf8"))]) {
      assert.doesNotMatch(body, /\b(homes?|glass(es)?|hubs?|cells?|nodes?|doors?)\b/i)
    }
  })

  test("lay the page out in tracks that never grow past it", () => {
    const css = read("src/index.css")
    assert.match(css, /\.figs \{[^}]*grid-template-columns: repeat\(6, minmax\(0, 1fr\)\);/)
    assert.match(css, /\.cols \{[^}]*grid-template-columns: minmax\(0, 1\.8fr\) minmax\(0, 1fr\);/)
    assert.match(css, /@media \(max-width: 1099px\) \{[^@]*grid-template-columns: repeat\(3, minmax\(0, 1fr\)\);[^@]*\.cols \{\s*grid-template-columns: minmax\(0, 1fr\);/)
    // A narrow page draws each card as two lines, with no table heading.
    assert.match(css, /@media \(max-width: 759px\) \{[^@]*\.r\.hd \{\s*display: none;/)
    assert.match(css, /@media \(max-width: 639px\) \{[^@]*grid-template-columns: repeat\(2, minmax\(0, 1fr\)\);/)
    // Every track of a card's row may shrink below its content.
    for (const row of css.matchAll(/\.r\.(open|done) \{\s*grid-template-columns: ([^;]*);/g)) {
      assert.doesNotMatch(row[2].replace(/minmax\(0, [^)]*\)/g, ""), /\d+fr|auto/, row[1])
    }
  })

  test("its dependencies are exactly the react template's, and its lockfile's root names the same", () => {
    const template = reactTemplatePackages()
    const pkg = JSON.parse(read("package.json"))
    assert.equal(pkg.name, "overview")
    assert.deepEqual(pkg.dependencies, template.dependencies)
    assert.deepEqual(pkg.devDependencies, template.devDependencies)
    const lock = JSON.parse(read("package-lock.json"))
    assert.equal(lock.name, "overview")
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

describe("a press no answer came to", () => {
  test("says it is not known whether it took, and to check the card before trying again", async () => {
    const {cyfr, answers} = sdk()
    answers.push({outcome: "refused", reason: "uncertain"})
    assert.equal(await clearNote(cyfr, overview(pictured(), NOW).open.find((c) => c.clears)), "No answer came, so it is not known whether this took: check the card before trying again")
  })
})

test("the page ends clear of the dock and Aqua's icon, which float over the screen's foot", () => {
  endsClear(read("src/index.css"), "main", 2)
})
