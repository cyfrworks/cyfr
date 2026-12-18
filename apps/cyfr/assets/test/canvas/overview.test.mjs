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
  NOTHING,
  answerCard,
  askAqua,
  bound,
  canvas,
  chooseCard,
  dismissCard,
  editAct,
  openEdit,
  saveEdit,
  UNSAVED,
  fold,
  heading,
  overview,
  resynced,
  snapshotted,
  start
} from "../../../../../seed/entries/local/t/overview/2.0.0/src/model.ts"
import * as model from "../../../../../seed/entries/local/t/overview/2.0.0/src/model.ts"

const VERSION = new URL("../../../../../seed/entries/local/t/overview/2.0.0/", import.meta.url)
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
  const calls = {ready: 0, card: [], settings: []}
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
    settings(page) {
      calls.settings.push(page)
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

// The picture heard whole, as after an open: each item at its own
// revision, then its snapshot; the person's zone told.
const pictured = (items = workspace.picture, thread = {kind: "workspace", id: THREAD, title: "Move the blog"}) => {
  const opened = canvas(bound(EMPTY, thread), {appearance: {time_zone: ZONE}})
  return snapshotted(items.reduce((held, it) => fold(held, it, it.revision), resynced(opened)))
}
const own = (fields = {}) => ({...workspace.picture.find((it) => it.kind === "thread"), revision: 300, status: "open", done: 0, of: 0, at_work: [], ...fields})
const names = (cards) => cards.map((c) => [c.title, c.inside.map((i) => i.title)])

describe("the streams", () => {
  test("are the thread's cards, read by the vector's envelope, and what waits for the person, each opened once; ready() follows every open, a refused one among them", async () => {
    assert.equal(vector.stream, CARDS)
    assert.equal(vector.envelope.key, "id")
    assert.deepEqual(vector.envelope.reread, ["reset"])
    const state = pictured()
    assert.equal(fold(state, {id: THREAD, kind: "reset", revision: 900, at: "2026-12-05T10:00:00Z"}, 900), state)

    const opened = sdk()
    const states = []
    const stop = start(opened.cyfr, (s) => states.push(s))
    assert.deepEqual(opened.opens.map((o) => [o.name, o.subject]), [[CARDS, null], [ATTENTION, null]])
    opened.opens[0].accept()
    await settle()
    assert.equal(opened.calls.ready, 0)
    opened.opens[1].accept()
    await settle()
    assert.equal(opened.calls.ready, 1)
    for (const it of workspace.picture) opened.opens[0].send(CARDS, it)
    opened.opens[0].send("snapshot")
    assert.equal(states.at(-1).told, true)
    assert.equal(overview(states.at(-1), NOW).title, "Move the blog")
    stop()

    const refused = sdk()
    const later = []
    start(refused.cyfr, (s) => later.push(s))
    refused.opens[0].refuse(new Error("This canvas may not read the thread's cards."))
    refused.opens[1].refuse(new Error("This canvas may not read what waits for you."))
    await settle()
    assert.equal(refused.calls.ready, 1)
    assert.equal(later.at(-1).refusal, "This canvas may not read the thread's cards.")
    assert.equal(refused.opens.length, 2)
  })
})

// The shared thread of the wire's vector, as the SDK's tests read it: a
// canvas's open on a chat of several people.
const SHARED = fixture.shared.handshake.valid[0].reply.canvas.thread

describe("a shared thread", () => {
  test("is drawn under the chat's title, and what waits for the person, which its frame is refused, says nothing", async () => {
    assert.equal(SHARED.kind, "shared")
    assert.deepEqual(bound(EMPTY, SHARED).thread, {kind: "shared", id: SHARED.id, title: SHARED.title})
    const opened = sdk(SHARED)
    const states = []
    const stop = start(opened.cyfr, (s) => states.push(s))
    assert.equal(overview(states.at(-1) ?? bound(EMPTY, SHARED), NOW).title, SHARED.title)
    opened.opens[0].accept()
    opened.opens[1].refuse(new Error("This canvas may not read what waits for you."))
    await settle()
    assert.equal(opened.calls.ready, 1)
    for (const it of workspace.picture) opened.opens[0].send(CARDS, it.kind === "thread" ? {...it, id: SHARED.id, title: SHARED.title, at_work: []} : it)
    opened.opens[0].send("snapshot")
    const view = overview(states.at(-1), NOW)
    assert.equal(view.title, SHARED.title)
    assert.equal(states.at(-1).refusal, null)
    assert.deepEqual(view.asks, [])
    assert.deepEqual(names(view.open), names(overview(pictured(), NOW).open))
    stop()
  })

  test("with nothing made says to ask Aqua for a card, as no card is added by hand and no Aqua writes one unasked, and offers no way to Aqua's panel", () => {
    assert.equal(model.emptyWords(bound(EMPTY, SHARED).thread), "No cards yet. Ask your Aqua to add one.")
    assert.match(page(), /\{!shared && \(\s*<button type="button" className="btn primary" onClick=\{\(\) => askAqua\(cyfr\)\}>/)
  })
})

describe("the heading", () => {
  test("is the daily thread's day as a person writes it, the thread's own when its title names one, and a workspace or shared thread's title", () => {
    const daily = {kind: "daily", id: "daily", title: "2026-12-18"}
    const said = (y, m, d) => new Date(Date.UTC(y, m - 1, d)).toLocaleDateString(undefined, {weekday: "long", month: "long", day: "numeric", timeZone: "UTC"})
    assert.equal(heading(daily, "2026-12-18", NOW, ZONE), said(2026, 12, 18))
    assert.doesNotMatch(heading(daily, "2026-12-18", NOW, ZONE), /2026-12-18/)
    // The title's day is that calendar day in every zone.
    assert.equal(heading(daily, "2026-12-18", NOW, "Pacific/Kiritimati"), said(2026, 12, 18))
    // A title that names no day: today's, in the person's zone (18:45 in Tokyo on the 5th).
    assert.equal(heading(daily, "Today", NOW, "Asia/Tokyo"), said(2026, 12, 5))
    assert.equal(heading({kind: "daily", id: "daily", title: ""}, "", Date.parse("2026-12-05T23:30:00Z"), "Asia/Tokyo"), said(2026, 12, 6))
    assert.equal(heading({kind: "workspace", id: "t", title: "Move the blog"}, "", NOW, ZONE), "Move the blog")
    assert.equal(heading({kind: "workspace", id: "t", title: "2026-12-18"}, "", NOW, ZONE), "2026-12-18")
    // The page draws it, and neither the canvas's own name nor a card's code.
    const view = overview(pictured([...vector.bindings.daily.picture], {kind: "daily", id: "daily", title: "2026-12-05"}), NOW)
    assert.equal(view.title, said(2026, 12, 5))
    assert.doesNotMatch(page(), /Overview ·|card_key|card\.key\b/)
    assert.doesNotMatch(read("src/model.ts"), /card_key/)
  })

  test("says how a thread stands in the panel's words, and nothing of a thread with no card: a new one is not Finished", () => {
    assert.equal(overview(pictured(), NOW).status, "Needs you")
    assert.equal(overview(pictured([own({status: "done"})]), NOW).status, "")
    assert.equal(overview(pictured([own({status: "done", closed_more: 1})]), NOW).status, "Finished")
    assert.equal(overview(pictured([own({status: "done"}), card("fin", 301, {mark: "done", stands: "done", closed_at: "2026-12-05T09:40:00Z"})]), NOW).status, "Finished")
  })
})

describe("the sentence under the title", () => {
  test("says the open cards, the tasks done, who is at work, what finished today and the crew's time, each only when it counts something", () => {
    assert.deepEqual(overview(pictured(), NOW).said, ["6 open", "1 of 2 tasks done", "Ada at work", "1 finished today", "50 min of crew time"])
    // C3, the group, the two inside it and the answered question finished
    // today; one more open card was not sent.
    const later = overview(pictured([...workspace.picture, ...LATER]), NOW)
    assert.deepEqual(later.said, ["7 open", "1 of 2 tasks done", "Ada at work", "5 finished today", "58 min of crew time"])
    // In Tokyo it is 18:45, and 18:00 UTC of the day before was 03:00 there
    // today: yesterday's card finished today.
    const tokyo = overview(canvas(pictured([...workspace.picture, ...LATER]), {appearance: {time_zone: "Asia/Tokyo"}}), NOW)
    assert.equal(tokyo.said[3], "6 finished today")
    assert.equal(later.earlierCount, 3)
  })

  test("on a thread with nothing says nothing, and the page then draws one line and the way to Aqua, with no section", () => {
    const view = overview(pictured([own()]), NOW)
    assert.deepEqual(view.said, [])
    assert.equal(view.bare, true)
    assert.equal(view.day, null)
    assert.deepEqual([view.waiting, view.open, view.crew, view.today, view.earlier], [[], [], [], [], []])
    assert.equal(model.emptyWords({kind: "workspace", id: "t", title: "T"}), NOTHING)
    assert.equal(model.emptyWords({kind: "daily", id: "daily", title: ""}), NOTHING)
    assert.equal(NOTHING, "Nothing here yet. Ask Aqua for something and its cards show here.")
    assert.match(page(), /\{state\.told && view\.bare && \(\s*<div className="empty">\s*<p>\{emptyWords\(state\.thread\)\}<\/p>/)
    // Each section is drawn only when it holds something: no count of zero,
    // no line saying nothing is there.
    const source = page()
    for (const gate of [
      "(view.waiting.length > 0 || view.asks.length > 0) && (",
      "{view.day && (",
      "{(view.open.length > 0 || view.openMore > 0) && (",
      "{view.crew.length > 0 && (",
      "{(view.todayCount > 0 || view.earlierCount > 0) && ("
    ]) assert.ok(source.includes(gate), gate)
    assert.doesNotMatch(source + read("src/model.ts"), /Nothing open|Nobody|No jobs today|None yet|top bar|className="fig/)
    // A card not sent is still a card: the thread is not bare.
    assert.equal(overview(pictured([own({open_more: 2})]), NOW).bare, false)
    const {cyfr, calls} = sdk()
    askAqua(cyfr)
    assert.deepEqual(calls.settings, ["aqua"])
  })
})

describe("what waits on the person", () => {
  test("is the cards that wait, the oldest first, not among the open ones, each with its text and how long it has waited", () => {
    const view = overview(pictured(), NOW)
    assert.deepEqual(view.waiting.map((c) => [c.title, c.asks, c.made, c.age, c.mark]), [
      ["Where should it run?", "one", at("09:20"), "25 min", "Needs you"],
      ["What comes over from the old blog?", "many", at("09:22"), "23 min", "Needs you"]
    ])
    assert.equal(view.waiting[0].text, "I recommend Fly: it keeps the old addresses.")
    assert.deepEqual(view.open.map((c) => c.title), ["Ship the site", "Write the pages", "Old addresses keep working", "Walk at noon"])
  })

  test("and what waits elsewhere, said in the same part as a line by its name: never a rival count", async () => {
    const opened = sdk()
    const states = []
    const stop = start(opened.cyfr, (s) => states.push(s))
    const lines = () => overview(states.at(-1), NOW).asks.map((a) => [a.label, a.word, a.age])
    const asked = (id, kind, label, since = "2026-12-05T09:42:00Z") => ({kind, id, label, since, destination: {kind: "ref", page: null, ref: id}, outcome: null})
    const told = opened.opens[1]
    assert.equal(told.name, ATTENTION)
    for (const open of opened.opens) open.accept()
    await settle()

    told.send("resync")
    told.send(ATTENTION, asked("q1", "question", "http wants to read a page"))
    told.send(ATTENTION, asked("c1", "confirmation", "Add the program", "2026-12-05T09:30:00Z"))
    // What leads to a page is not the thread's day: a run that failed.
    told.send(ATTENTION, {kind: "failed_run", id: "r1", label: "http", destination: {kind: "page", page: "executions", ref: "r1"}})
    // A fresh picture stands only once it is whole.
    assert.deepEqual(lines(), [])
    told.send("snapshot")
    assert.deepEqual(lines(), [["http wants to read a page", "a question", "3 min"], ["Add the program", "to confirm", "15 min"]])
    assert.match(page(), /<section className="sec waiting" aria-label="Needs you">\s*<h2 className="sh">Needs you<\/h2>\s*\{view\.waiting\.map[\s\S]*?\{view\.asks\.map/)

    told.send(ATTENTION, {kind: "removed", id: "q1", destination: null, outcome: "expired"})
    assert.deepEqual(lines(), [["Add the program", "to confirm", "15 min"]])
    told.send("resync")
    assert.equal(lines().length, 1)
    told.send("snapshot")
    assert.deepEqual(lines(), [])
    told.send(ATTENTION, asked("g1", "grant_request", "weather-lookup"))
    assert.deepEqual(lines(), [["weather-lookup", "a request", "3 min"]])
    // Where it may not read them, it says none.
    told.send("denied")
    assert.deepEqual(lines(), [])
    stop()
  })
})

describe("the cards", () => {
  test("open ones say their kind, what holds them, who is on them and since when, how long they have been open, and what Dismiss takes with it", () => {
    const view = overview(pictured(), NOW)
    assert.deepEqual(view.open.map((c) => [c.title, c.kind, c.within, c.workers, c.since, c.age, c.mark, c.dismiss]), [
      ["Ship the site", "group", "", [], "", "45 min", "", "Dismiss with all inside"],
      ["Write the pages", "task", "Ship the site", ["Ada"], at("09:07"), "40 min", "", "Dismiss"],
      ["Old addresses keep working", "note", "", [], "", "20 min", "", "Dismiss"],
      ["Walk at noon", "", "", [], "", "19 min", "", "Dismiss"]
    ])
    // Every open card's row offers Dismiss, in that word.
    assert.match(page(), /<button type="button" className="btn" onClick=\{\(\) => dismissCard\(cyfr, card\)\.then\(say\)\}>\s*\{card\.dismiss\}/)
    assert.doesNotMatch(page() + read("src/model.ts"), /\bClear\b|clearNote|clears/)
  })

  test("an open one the person answered is marked Answered, with what was picked and written", () => {
    const answered = {...wire("Where should it run?"), revision: 400, waits: false, question: null, answer: {picked: ["Fly"], words: "soon", at: "2026-12-05T09:44:00Z"}}
    const view = overview(pictured([...workspace.picture, answered]), NOW)
    const row = view.open.find((c) => c.title === "Where should it run?")
    assert.deepEqual([row.mark, row.choices.filter((c) => c.picked).map((c) => c.label), row.words], ["Answered", ["Fly"], "soon"])
    assert.equal(view.waiting.some((c) => c.id === row.id), false)
    // A finished card carries a mark only when it was dropped.
    const later = overview(pictured([...workspace.picture, ...LATER]), NOW)
    assert.deepEqual([...later.today, ...later.today[0].inside].map((c) => c.mark), ["", "", "", "", "Dropped"])
  })

  test("finished today are newest first, the cards inside a finished one under it, each by who finished it", () => {
    const view = overview(pictured([...workspace.picture, ...LATER]), NOW)
    assert.deepEqual(names(view.today), [["Retire the old host", ["Turn the old host off", "Keep its last backup"]], ["Keep the comments?", []], ["Pick the theme", []]])
    assert.deepEqual(names(view.earlier), [["Count the readers", []]])
    const rows = [...view.today, ...view.today[0].inside]
    assert.deepEqual(rows.map((c) => [c.title, c.by, c.closedAt, c.dropped, c.within, c.dismiss]), [
      ["Retire the old host", "Aqua", at("09:40"), false, "", ""],
      ["Keep the comments?", "You", at("09:33"), false, "", ""],
      ["Pick the theme", "Aqua", at("09:30"), false, "Ship the site", ""],
      ["Turn the old host off", "Kai", at("09:38"), false, "Retire the old host", ""],
      ["Keep its last backup", "Aqua", at("09:35"), true, "Retire the old host", ""]
    ])
    assert.equal(view.todayCount, 5)
    assert.equal(view.earlier[0].closedAt.endsWith(at("18:00")), true)
  })

  test("each finished card counts and is listed by its own day, under the card holding it only when both finished that day", () => {
    // A group finished today holding a task finished yesterday.
    const group = card("span_g", 301, {title: "Retire the old host", card_kind: "group", mark: "done", stands: "done", closed_at: "2026-12-05T09:40:00Z"})
    const task = card("span_t", 302, {title: "Turn the old host off", mark: "done", stands: "done", inside: "span_g", closed_at: "2026-12-04T17:00:00Z"})
    const view = overview(pictured([own(), group, task]), NOW)
    assert.deepEqual([view.todayCount, view.earlierCount], [1, 1])
    assert.deepEqual(view.said, ["1 finished today"])
    assert.deepEqual([names(view.today), names(view.earlier)], [[["Retire the old host", []]], [["Turn the old host off", []]]])
    assert.equal(view.earlier[0].within, "Retire the old host")

    // A group finished yesterday holding a task finished today.
    const before = overview(pictured([own(), {...group, closed_at: "2026-12-04T17:00:00Z"}, {...task, closed_at: "2026-12-05T09:40:00Z"}]), NOW)
    assert.deepEqual([before.todayCount, before.earlierCount], [1, 1])
    assert.deepEqual([names(before.today), names(before.earlier)], [[["Turn the old host off", []]], [["Retire the old host", []]]])
  })

  test("on the daily thread, those not sent finished today, the one day its binding sends", () => {
    const daily = vector.bindings.daily
    const item = {...daily.picture.find((it) => it.id === "daily"), revision: 900, closed_more: 4}
    const view = overview(pictured([...daily.picture, item], {kind: "daily", id: "daily", title: "Today"}), Date.parse("2026-12-05T09:00:00Z"))
    assert.equal(view.todayCount, 1 + 4)
    assert.equal(view.earlierCount, 0)
  })
})

describe("the crew", () => {
  test("is the members seen in the thread's jobs, at work first, then asked, then free, each saying what they are on by its title or did today", () => {
    const view = overview(pictured([...workspace.picture, ...LATER]), NOW)
    assert.deepEqual(view.crew.map((m) => [m.name, m.state, m.on, m.word, m.line]), [
      ["Ada", "at_work", "Write the pages", "38 min", "1 job today"],
      ["Mira", "asked", "Old addresses keep working", "Asked", "1 job today"],
      ["Kai", "free", "", "Free", `Free since ${at("09:38")} · 1 job today`],
      ["Lin", "free", "", "Free", `Free since ${at("09:14")} · 1 job today`]
    ])
    // Each member a colour of their own, the same in every section.
    assert.deepEqual(view.hues, {Ada: 0, Kai: 1, Lin: 2, Mira: 3})
    assert.deepEqual(view.crew.map((m) => m.hue), [0, 3, 1, 2])
    assert.deepEqual(view.day.lanes.map((l) => [l.name, l.hue]), [["Lin", 2], ["Ada", 0], ["Kai", 1]])
  })

  test("with no job in the thread is no part of the page, and the sentence says nothing of it", () => {
    const view = overview(pictured(workspace.picture.filter((it) => it.kind !== "job").map((it) => (it.kind === "thread" ? {...it, at_work: []} : it))), NOW)
    assert.deepEqual(view.crew, [])
    assert.deepEqual(view.said, ["6 open", "1 of 2 tasks done", "1 finished today"])
  })
})

describe("today's time line", () => {
  test("is the cards made and finished today and a lane per member who worked, in the order they began, on one axis from the first ten-minute mark to now", () => {
    const view = overview(pictured(), NOW)
    assert.equal(view.day.from, at("09:00"))
    assert.deepEqual(view.day.ticks, [at("09:00"), at("09:11"), at("09:22"), at("09:33"), at("09:45")])
    assert.deepEqual(view.day.lanes.map((l) => [l.name, l.bars]), [
      ["Lin", [{left: 4.44, width: 26.67, live: false, said: `${at("09:02")} to ${at("09:14")}`}]],
      ["Ada", [{left: 15.56, width: 84.44, live: true, said: `${at("09:07")} to now`}]]
    ])
    assert.equal(view.day.lanes[1].said, `Ada: ${at("09:07")} to now`)
    // Each card where it was made, and the finished one where it closed too.
    assert.deepEqual(view.day.marks.map((m) => [m.kind, m.left, m.said]), [
      ["made", 0, `Ship the site: made ${at("09:00")}`],
      ["made", 11.11, `Write the pages: made ${at("09:05")}`],
      ["made", 22.22, `Pick the theme: made ${at("09:10")}`],
      ["made", 44.44, `Where should it run?: made ${at("09:20")}`],
      ["made", 48.89, `What comes over from the old blog?: made ${at("09:22")}`],
      ["made", 55.56, `Old addresses keep working: made ${at("09:25")}`],
      ["made", 57.78, `Walk at noon: made ${at("09:26")}`],
      ["done", 66.67, `Pick the theme: finished ${at("09:30")}`]
    ].sort((a, b) => a[1] - b[1]))
    assert.equal(view.day.said, "7 cards made, 1 finished")
    assert.match(page(), /<section className="sec day" aria-label="Today">/)
  })

  test("marks a dropped card apart, and stands on a day with cards and no job", () => {
    const dropped = card("gone", 301, {title: "Keep its last backup", mark: "dropped", stands: "dropped", made_at: "2026-12-05T09:20:00Z", closed_at: "2026-12-05T09:35:00Z"})
    const view = overview(pictured([own(), dropped]), NOW)
    assert.deepEqual(view.day.lanes, [])
    assert.deepEqual(view.day.marks.map((m) => [m.kind, m.said]), [["made", `Keep its last backup: made ${at("09:20")}`], ["dropped", `Keep its last backup: dropped ${at("09:35")}`]])
    assert.equal(view.day.from, at("09:15"))
  })

  test("leaves out a job and a card of an earlier day and a job not yet started, and is none on a day with neither", () => {
    const later = overview(pictured([...workspace.picture, ...LATER]), NOW)
    assert.deepEqual(later.day.lanes.map((l) => l.name), ["Lin", "Ada", "Kai"])
    assert.equal(later.day.marks.some((m) => m.said.startsWith("Count the readers: finished")), false)
    const tomorrow = overview(pictured(), Date.parse("2026-12-06T12:00:00Z"))
    // Ada still at work: her job ran from midnight; no card is of that day.
    assert.deepEqual(tomorrow.day.lanes.map((l) => [l.name, l.bars[0].left]), [["Ada", 0]])
    assert.deepEqual(tomorrow.day.marks, [])
    const ended = workspace.picture.filter((it) => !(it.kind === "job" && it.status === "at work"))
    assert.equal(overview(pictured(ended), Date.parse("2026-12-06T12:00:00Z")).day, null)
  })
})

describe("the acts", () => {
  test("a question that asks one is answered by a press on a choice, one act with the words the form holds; one that asks many by Send", async () => {
    const {cyfr, calls, answers} = sdk()
    const view = overview(pictured(), NOW)
    const [one, many] = view.waiting
    assert.equal(await chooseCard(cyfr, one, {picked: [], words: " soon "}, 1), null)
    // A pick the draft held gives way to the choice pressed.
    assert.equal(await chooseCard(cyfr, one, {picked: [0], words: ""}, 2), null)
    assert.equal(await answerCard(cyfr, many, {picked: [0, 2], words: ""}), null)
    assert.equal(await answerCard(cyfr, many, BLANK), "Pick a choice or write an answer first")
    answers.push({outcome: "refused", reason: "rate_limited", at: 0})
    assert.equal(await chooseCard(cyfr, one, BLANK, 0), "Too many at once: try again in a minute")
    assert.deepEqual(calls.card, [
      [{card: one.id, act: "answer", question: wire("Where should it run?").question, picked: [1], words: "soon"}],
      [{card: one.id, act: "answer", question: wire("Where should it run?").question, picked: [2]}],
      [{card: many.id, act: "answer", question: wire("What comes over from the old blog?").question, picked: [0, 2]}],
      [{card: one.id, act: "answer", question: wire("Where should it run?").question, picked: [0]}]
    ])
    // The page sends a choice of a card that asks one at once, picks on any
    // other, and takes no second press while an answer is on its way.
    const form = page().slice(page().indexOf("function Waiting("), page().indexOf("function AskRow("))
    assert.match(form, /onClick=\{\(\) => \(one \? sent\(\(\) => chooseCard\(cyfr, card, draft, index\)\) : setDraft\(pick\(draft, card, index\)\)\)\}/)
    assert.match(form, /if \(sending\) return;/)
    assert.match(form, /\{sending \? "Sending…" : "Send"\}/)
    // Its buttons say they are busy and stay enabled, and its box is read
    // only, so the focus stays where the press was made.
    assert.equal([...form.matchAll(/aria-disabled=\{sending\}/g)].length, 2)
    assert.match(form, /readOnly=\{sending\}/)
    assert.doesNotMatch(form, /\sdisabled=/)
    // On a card that asks one, Send stands only once words are written, or
    // where the card has no choice to press.
    assert.match(form, /\{\(!one \|\| card\.choices\.length === 0 \|\| draft\.words\.trim\(\) !== "" \|\| sending\) && \(\s*<button type="button" className="btn primary"/)
  })

  test("any open card is dismissed in place, one act; a refused one is said in its words", async () => {
    const {cyfr, calls, answers} = sdk()
    const view = overview(pictured(), NOW)
    const note = view.open.find((c) => c.kind === "note")
    const task = view.open.find((c) => c.kind === "task")
    assert.equal(await dismissCard(cyfr, note), null)
    assert.equal(await dismissCard(cyfr, task), null)
    answers.push({outcome: "refused", reason: "rate_limited", at: 0})
    assert.equal(await dismissCard(cyfr, note), "Too many at once: try again in a minute")
    assert.deepEqual(calls.card, [[{card: note.id, act: "dismiss"}], [{card: task.id, act: "dismiss"}], [{card: note.id, act: "dismiss"}]])
  })
})

describe("an open card's Edit", () => {
  test("changes its title and text in place: Save sends only what changed on the revision Edit opened on, nothing when nothing changed, and a stale Save stays on the person's words to save again", async () => {
    const open = overview(pictured(), NOW).open.find((it) => it.title === "Write the pages")
    assert.ok(open.revision > 0)
    const edit = openEdit(open)
    assert.deepEqual(edit, {card: open.id, read: {title: open.title, text: open.text}, base: open.revision})
    assert.equal(editAct(edit, edit.read), null)
    const {cyfr, calls, answers} = sdk()
    assert.equal(await saveEdit(cyfr, edit, edit.read), null)
    assert.deepEqual(calls.card, [])
    answers.push({outcome: "refused", reason: "stale", revision: open.revision + 3}, {outcome: "accepted"})
    const mine = {title: "Write the four pages", text: open.text}
    assert.equal(await saveEdit(cyfr, edit, mine), UNSAVED)
    assert.equal(edit.base, open.revision + 3)
    assert.equal(await saveEdit(cyfr, edit, mine), null)
    assert.deepEqual(calls.card, [
      [{card: open.id, act: "change", set: {title: "Write the four pages"}, base: open.revision}],
      [{card: open.id, act: "change", set: {title: "Write the four pages"}, base: open.revision + 3}]
    ])
    // Every open card's row offers it beside Dismiss, and its form saves
    // through the model, one Save at a time.
    const row = page().slice(page().indexOf("function OpenRow("), page().indexOf("const WORDS"))
    assert.match(row, /onClick=\{\(\) => setEditing\(\{ edit: openEdit\(card\), title: card\.title, text: card\.text \}\)\}>\s*Edit/)
    assert.match(row, /if \(!editing \|\| saving\) return;\s*setSaving\(true\);\s*saveEdit\(cyfr, editing\.edit, editing\)/)
    assert.match(row, /if \(words === null\) setEditing\(null\);/)
  })
})

describe("the manifest", () => {
  test("is the overview at 2.0.0, reading the cards and what waits for the person, with an answer, a dismissal and a change of a card's words its only acts", () => {
    const m = manifest()
    assert.equal(m.name, "overview")
    assert.equal(m.version, "2.0.0")
    assert.equal(m.type, undefined)
    const block = m.tincture
    assert.deepEqual(Object.keys(block).sort(), ["build", "canvas", "entry", "icon", "tagline"])
    assert.deepEqual(Object.keys(block.canvas).sort(), ["acts", "data"])
    assert.deepEqual(block.canvas.data, [CARDS, ATTENTION])
    assert.deepEqual(block.canvas.acts, ["answer.words", "dismiss", "change.words"])
  })

  test("declares no feed, preference or params, and the page asks the SDK for nothing but its streams, its acts and Aqua's panel", () => {
    const block = manifest().tincture
    for (const key of ["feeds", "prefs", "chrome", "widgets", "params"]) {
      assert.equal(block[key], undefined, key)
      assert.equal(block.canvas[key], undefined, key)
    }
    const sdkType = read("src/model.ts").match(/export interface Sdk \{([\s\S]*?)\n\}/)[1]
    assert.deepEqual([...sdkType.matchAll(/^ {2}(?:readonly )?(\w+)[(:]/gm)].map((m) => m[1]), ["on", "stream", "thread", "card", "settings", "ready"])
    assert.match(read("src/cyfr.d.ts"), /declare const cyfr: import\("\.\/model"\)\.Sdk;/)
    // The page calls the SDK at its start and in a press's handler, never
    // while it draws.
    const calls = [...page().matchAll(/(\w+)\(cyfr\b/g)].map((m) => m[1])
    assert.deepEqual([...new Set(calls)].sort(), ["answerCard", "askAqua", "chooseCard", "dismissCard", "saveEdit", "start"])
    assert.doesNotMatch(read("src/model.ts") + page(), /\b(request|grant|press)\(/)
    // The one page it opens is Aqua's panel.
    assert.deepEqual([...read("src/model.ts").matchAll(/sdk\.settings\(([^)]*)\)/g)].map((m) => m[1]), ['"aqua"'])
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

  test("lay the page out in tracks that never grow past it, the parts in one order at every width", () => {
    const css = read("src/index.css")
    assert.match(css, /\.cols \{[^}]*grid-template-columns: minmax\(0, 1\.8fr\) minmax\(0, 1fr\);/)
    assert.match(css, /@media \(max-width: 1099px\) \{\s*\.cols \{\s*grid-template-columns: minmax\(0, 1fr\);/)
    // No part is moved before another on a narrow page.
    assert.doesNotMatch(css, /\border:/)
    // Every track of a card's row may shrink below its content.
    const rows = [...css.matchAll(/\.r\.(open|done) \{\s*grid-template-columns: ([^;]*);/g)]
    assert.equal(rows.length, 2)
    for (const row of rows) assert.doesNotMatch(row[2].replace(/minmax\(0, [^)]*\)/g, ""), /\d+fr|auto|\d+px/, row[1])
  })

  test("write nothing under 12px: 14px for what is read, 13px for what is secondary, 12px for a label, the title alone larger", () => {
    const css = read("src/index.css")
    assert.match(css, /:root \{[^}]*font-size: 14px;/)
    const sizes = [...css.matchAll(/font-size: ([\d.]+)px/g)].map((m) => Number(m[1]))
    assert.deepEqual([...new Set(sizes)].sort((a, b) => a - b), [12, 13, 14, 22])
    assert.match(css, /\.sh \{[^}]*font-size: 12px;[^}]*text-transform: uppercase;/)
  })

  test("write every colour as a role with a light and a dark value, in the one block that opens the stylesheet, and none in place", () => {
    const css = read("src/index.css")
    const block = css.match(/^[\s\S]*?\n:root \{\n([\s\S]*?)\n\}\n/)
    assert.ok(block, "the stylesheet opens with its roles")
    assert.match(block[1], /^ {2}color-scheme: light dark;$/m)
    const roles = [...block[1].matchAll(/^ {2}(--[\w-]+): (.*);$/gm)]
    assert.ok(roles.length >= 17)
    for (const [, name, value] of roles) assert.match(value, /^light-dark\((#[0-9a-f]{6}|rgb\([^)]*\)), (#[0-9a-f]{6}|rgb\([^)]*\))\)$/, name)
    for (const name of ["base", "raised", "overlay", "accent", "accent-2", "t1", "t2", "t3", "line", "ok", "bad", "warn", "info", "on-accent", "on-warn", "shade", "sheen", "hue-0", "hue-7"]) {
      assert.ok(roles.some(([, role]) => role === `--${name}`), name)
    }
    const rest = css.slice(block.index + block[0].length).replace(/\/\*[\s\S]*?\*\//g, "")
    assert.doesNotMatch(rest, /#[0-9a-f]{3,8}\b|\b(rgba?|hsla?|light-dark)\(|color-scheme|:\s*(white|black|red|green|blue|orange|yellow|gray|grey)\b/i)
    assert.doesNotMatch(page(), /#[0-9a-f]{3,8}\b|\b(rgba?|hsla?)\(/i)
  })

  test("make a press a pill 32px tall, 40px on a narrow page", () => {
    const css = read("src/index.css")
    assert.match(css, /\.btn \{[^}]*min-height: 32px;[^}]*border-radius: 999px;/)
    assert.match(css, /@media \(max-width: 600px\) \{[\s\S]*?\.btn,\s*\.waitrow input \{\s*min-height: 40px;/)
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
    assert.equal(await dismissCard(cyfr, overview(pictured(), NOW).open[0]), "No answer came, so it is not known whether this took: check the card before trying again")
  })
})

test("the page ends clear of the dock and Aqua's icon, which float over the screen's foot", () => {
  endsClear(read("src/index.css"), "main", 2)
})
