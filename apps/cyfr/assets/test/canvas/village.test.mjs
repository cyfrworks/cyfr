// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The shipped village (seed/entries/local/t/village): its model,
// everything the page does apart from painting and drawing, run here as
// the page runs it (Node strips its types), against a stand-in for
// window.cyfr; and what its sources hold. The canvas proof draws it and
// acts in it in a browser (tests/canvas-proof, village_layout and
// village_act).

import assert from "node:assert/strict"
import {readFileSync, readdirSync} from "node:fs"
import {describe, test} from "node:test"

import {endsClear} from "./foot.mjs"
import {fixture} from "../sdk/support.mjs"

import {
  BLANK,
  CARDS,
  EMPTY,
  GAP,
  LINK_GONE,
  LINK_NOT_OPENED,
  MARGIN,
  STALE,
  NARROW_COLUMNS,
  SKY,
  SKY_SHARE,
  TITLE_COLUMNS,
  answerCard,
  bound,
  bounded,
  canvas,
  chooseCard,
  dismissCard,
  heading,
  fold,
  hueOf,
  labelWidth,
  layout,
  memberLabel,
  openEdit,
  openLink,
  prose,
  resynced,
  saveEdit,
  scaleFor,
  snapshotted,
  start,
  village
} from "../../../../../seed/entries/local/t/village/1.4.1/src/model.ts"
import * as model from "../../../../../seed/entries/local/t/village/1.4.1/src/model.ts"

const VERSION = new URL("../../../../../seed/entries/local/t/village/1.4.1/", import.meta.url)
const SCAFFOLD = new URL("../../../lib/compendium/scaffold.ex", import.meta.url)

const read = (path) => readFileSync(new URL(path, VERSION), "utf8")
const manifest = () => JSON.parse(read("cyfr-manifest.json"))
const page = () => read("src/Village.tsx")

const settle = () => new Promise((resolve) => setImmediate(resolve))

// window.cyfr as the village uses it: each stream open kept, opened or
// refused by the test; each card act kept, answered with the next of
// `answers`.
function sdk() {
  const opens = []
  const calls = {ready: 0, card: [], openLink: [], settings: []}
  const answers = []
  const cyfr = {
    thread: {kind: "workspace", id: THREAD, title: "Move the blog"},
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
    // cyfr.links's answer, each link with its place (the SDK's own tests
    // hold its grammar); the model reads it only as prose's argument.
    links: () => [],
    openLink(card, revision, url) {
      calls.openLink.push([card, revision, url])
      return Promise.resolve(answers.shift() ?? {outcome: "opened"})
    },
    settings(page, ref = null) {
      calls.settings.push([page, ref])
    },
    ready() {
      calls.ready += 1
    }
  }
  return {cyfr, opens, calls, answers}
}

// The stream's vector (tests/fixtures/cards_stream.json), which the other
// shipped canvases' tests read too: its workspace thread's binding, whose
// picture holds an open group holding an open task Ada is at work on and a
// task finished at 09:30, two waiting questions, a note, a card of a kind
// no look knows, and a job of Lin's that names no card.
const vector = JSON.parse(readFileSync(new URL("../../../../../tests/fixtures/cards_stream.json", import.meta.url), "utf8"))
const {workspace} = vector.bindings
const THREAD = workspace.subject
const wire = (title) => workspace.picture.find((it) => it.kind === "card" && it.title === title)
const OWN = workspace.picture.find((it) => it.kind === "thread")

// The village is drawn at 09:45 on the vector's day, in UTC.
const NOW = Date.parse("2026-12-05T09:45:00Z")
const ZONE = "UTC"
// A time as the page says it, in the person's locale.
const at = (hhmm, day = "2026-12-05") => new Date(`${day}T${hhmm}:00Z`).toLocaleTimeString(undefined, {hour: "2-digit", minute: "2-digit", timeZone: ZONE})

// Cards and jobs the vector does not carry, told after its picture.
const card = (id, revision, fields) => ({
  ...wire("Old addresses keep working"), id, revision, card_key: "", text: "", card_kind: "task", order: revision, ...fields
})
const job = (id, revision, fields) => ({
  kind: "job", id, revision, at: "2026-12-05T09:40:00Z", card: null, title: null, asked_at: null, delivered_at: null, ended_at: null, ...fields
})

// The picture heard whole, as after an open: each item at its own
// revision, then its snapshot; the person's zone told.
const pictured = (items = workspace.picture, thread = {kind: "workspace", id: THREAD, title: "Move the blog"}) => {
  const opened = canvas(bound(EMPTY, thread), {appearance: {time_zone: ZONE}})
  return snapshotted(items.reduce((held, it) => fold(held, it, it.revision), resynced(opened)))
}
// Each thing by its card's title, which is also what its label says.
const drawn = (view) => view.things.map((t) => [t.card.title, t.look, t.label])
const thingOf = (view, title) => view.things.find((t) => t.card.title === title)
// A day as the heading says it, in the person's locale.
const day = (iso) => new Date(`${iso}T00:00:00Z`).toLocaleDateString(undefined, {weekday: "long", month: "long", day: "numeric", timeZone: "UTC"})

describe("the stream", () => {
  test("is the thread's cards alone, read by the vector's envelope, opened once; ready() follows its open, a refused one too", async () => {
    assert.equal(vector.stream, CARDS)
    assert.equal(vector.envelope.key, "id")
    assert.deepEqual(vector.envelope.reread, ["reset"])
    const state = pictured()
    assert.equal(fold(state, {id: THREAD, kind: "reset", revision: 900, at: "2026-12-05T10:00:00Z"}, 900), state)

    const opened = sdk()
    const states = []
    const stop = start(opened.cyfr, (s) => states.push(s))
    assert.deepEqual(opened.opens.map((o) => [o.name, o.subject]), [[CARDS, null]])
    assert.equal(opened.calls.ready, 0)
    opened.opens[0].accept()
    await settle()
    assert.equal(opened.calls.ready, 1)
    for (const it of workspace.picture) opened.opens[0].send(CARDS, it)
    opened.opens[0].send("snapshot")
    assert.equal(states.at(-1).told, true)
    assert.equal(village(states.at(-1), NOW).title, "Move the blog")
    stop()

    const refused = sdk()
    const later = []
    start(refused.cyfr, (s) => later.push(s))
    refused.opens[0].refuse(new Error("This canvas may not read the thread's cards."))
    await settle()
    assert.equal(refused.calls.ready, 1)
    assert.equal(later.at(-1).refusal, "This canvas may not read the thread's cards.")
    assert.equal(refused.opens.length, 1)
  })
})

describe("what stands", () => {
  test("is each card by its order, an open group as its yard's sign with its cards after it, each by its look and with its state in words", () => {
    const view = village(pictured(), NOW)
    // A thing's label is its card's title, cut to the label's columns, and
    // never its key.
    assert.deepEqual(drawn(view), [
      ["Ship the site", "sign", "Ship the site"],
      ["Write the pages", "site", "Write the pages"],
      ["Pick the theme", "house", "Pick the theme"],
      ["Where should it run?", "lamp", "Where should it run?"],
      ["What comes over from the old blog?", "lamp", "What comes over fro…"],
      ["Old addresses keep working", "board", "Old addresses keep …"],
      ["Walk at noon", "hut", "Walk at noon"]
    ])
    for (const it of workspace.picture.filter((it) => it.kind === "card")) {
      assert.ok(it.card_key, it.title)
      assert.equal(JSON.stringify(view).includes(`"${it.card_key}`), false, `${it.card_key} is drawn nowhere`)
    }
    assert.equal(TITLE_COLUMNS, 20)
    const group = wire("Ship the site").id
    assert.deepEqual(view.things.map((t) => t.yards), [[group], [group], [group], [], [], [], []])
    assert.deepEqual(view.things.map((t) => t.tone), ["sign", "open", "built", "waits", "waits", "open", "open"])
    // What a label stands for, said in words for a person who cannot see
    // the picture: never by its colour or its drawing alone.
    assert.equal(thingOf(view, "Write the pages").said, `Task: Write the pages. Being built: Ada since ${at("09:07")}. In Ship the site.`)
    assert.equal(thingOf(view, "Pick the theme").said, `Task: Pick the theme. Built ${at("09:30")}. In Ship the site.`)
    assert.equal(thingOf(view, "Where should it run?").said, "Question: Where should it run?. Waits for you.")
    assert.equal(thingOf(view, "Ship the site").said, "Group: Ship the site. Open, fenced with the 2 cards inside it.")
    // A card with no title is labelled by its kind's word.
    const untitled = village(pictured([{...OWN, revision: 300}, card("u", 301, {card_key: "C9", title: "", card_kind: "note"})]), NOW)
    assert.deepEqual(drawn(untitled), [["", "board", "Note"]])
  })

  test("counts every card the stream sent by its own state, open groups and waiting questions among the open, and the crew at work by name; nothing that counts none is said", () => {
    const view = village(pictured(), NOW)
    assert.deepEqual([view.built, view.builtToday, view.open, view.waits, view.atWork], [1, 1, 6, 2, 1])
    assert.equal(view.sub, "1 built · 6 open · Ada at work")
    assert.equal(view.unsent, "")
    assert.equal(village(pictured([{...OWN, revision: 300, at_work: []}]), NOW).sub, "")
    assert.equal(village(pictured([{...OWN, revision: 300, at_work: []}, card("o", 301, {title: "Open one"})]), NOW).sub, "1 open")
    assert.doesNotMatch(read("src/model.ts") + page(), /builders? at work/)
  })

  test("a closed group is a hall holding its closed cards at any depth, its number counting them, an open card in it standing after it; each card counts by its own closed_at", () => {
    const own = {...OWN, revision: 300, at_work: [], open_more: 0, closed_more: 0}
    // A group finished today holding a task finished yesterday, a group
    // finished today, a card dropped today and a note still open.
    const hall = card("h", 301, {card_key: "C20", title: "Retire the old host", card_kind: "group", mark: "done", stands: "done", closed_at: "2026-12-05T09:40:00Z"})
    const old = card("h_old", 302, {card_key: "C21", title: "Turn the old host off", mark: "done", stands: "done", inside: "h", closed_at: "2026-12-04T17:00:00Z"})
    const inner = card("h_in", 303, {card_key: "C22", title: "Move its files", card_kind: "group", mark: "done", stands: "done", inside: "h", closed_at: "2026-12-05T09:20:00Z"})
    const deep = card("h_deep", 304, {card_key: "C23", title: "Keep its last backup", mark: "dropped", stands: "dropped", inside: "h_in", closed_at: "2026-12-05T09:10:00Z"})
    const left = card("h_open", 305, {card_key: "C24", title: "Tell the readers", card_kind: "note", stands: "open", inside: "h_in"})
    const view = village(pictured([own, hall, old, inner, deep, left]), NOW)
    assert.deepEqual(drawn(view), [["Retire the old host", "hall", "Retire the old host"], ["Tell the readers", "board", "Tell the readers"]])
    const built = thingOf(view, "Retire the old host")
    assert.equal(built.holds, 3)
    assert.deepEqual(built.inside.map((c) => [c.title, c.stands, c.closedToday]), [["Turn the old host off", "done", false], ["Move its files", "done", true], ["Keep its last backup", "dropped", true]])
    assert.match(built.said, /, 3 inside: Turn the old host off, built; /)
    assert.equal(thingOf(view, "Tell the readers").card.within, "Move its files")
    // Built: the hall, the task inside it and the inner group; today: the
    // hall and the inner group, each by its own day; the dropped is none.
    assert.deepEqual([view.built, view.builtToday, view.open], [3, 2, 1])

    // A group finished yesterday holding a task finished today.
    const before = village(pictured([own, {...hall, closed_at: "2026-12-04T17:00:00Z"}, {...old, closed_at: "2026-12-05T09:40:00Z"}]), NOW)
    assert.deepEqual([before.built, before.builtToday], [2, 1])
  })

  test("a dropped card is rubble and no building; a question answered and open is a lamp lit", () => {
    const own = {...OWN, revision: 300, at_work: []}
    const dropped = card("d", 301, {card_key: "C30", title: "Old theme", mark: "dropped", stands: "dropped", closed_at: "2026-12-05T09:00:00Z"})
    const answered = card("a", 302, {card_key: "C31", title: "Keep the comments?", card_kind: "question", waits: false, choices: ["Yes", "No"], answer: {picked: ["Yes"], words: "for now", at: "2026-12-05T09:32:00Z"}})
    const view = village(pictured([own, dropped, answered]), NOW)
    assert.deepEqual(drawn(view), [["Old theme", "rubble", "Old theme"], ["Keep the comments?", "lamp", "Keep the comments?"]])
    assert.equal(thingOf(view, "Keep the comments?").lit, true)
    assert.equal(thingOf(view, "Keep the comments?").said, "Question: Keep the comments?. Answered: Yes, for now.")
    assert.deepEqual([view.built, view.open], [0, 1])
  })

  test("a card whose inside loops back stands in the thread, drawn once", () => {
    const own = {...OWN, revision: 300}
    const a = card("la", 301, {card_key: "C40", title: "One", inside: "lb"})
    const b = card("lb", 302, {card_key: "C41", title: "Two", inside: "la"})
    const view = village(pictured([own, a, b]), NOW)
    assert.deepEqual(view.things.map((t) => t.card.title), ["One", "Two"])
    assert.equal(view.open, 2)
  })

  test("what the stream counted and did not send is said, and never drawn (X6): older finished cards on a workspace thread, more of today's on the daily", () => {
    const workspaceView = village(pictured([...workspace.picture, {...OWN, revision: 300, closed_more: 12, open_more: 3}]), NOW)
    assert.equal(workspaceView.unsent, "12 older finished cards and 3 more open are not drawn")
    assert.equal(workspaceView.open, 6 + 3)
    assert.equal(workspaceView.built, 1)
    assert.equal(village(pictured([...workspace.picture, {...OWN, revision: 300, closed_more: 1}]), NOW).unsent, "1 older finished card is not drawn")

    const daily = vector.bindings.daily
    const ownDaily = {...daily.picture.find((it) => it.id === "daily"), revision: 900, closed_more: 4, open_more: 0}
    const dailyView = village(pictured([...daily.picture, ownDaily], {kind: "daily", id: "daily", title: "Today"}), Date.parse("2026-12-05T09:00:00Z"))
    assert.equal(dailyView.unsent, "4 more finished today are not drawn")
    assert.equal(dailyView.title, day("2026-12-05"))
    // The daily binding's other threads are no cards of its village.
    assert.equal(dailyView.things.some((t) => t.card.title === "Move the blog"), false)
  })
})

describe("the crew", () => {
  test("stand where they are: at work and asked at the thing they are on, the rest by the fire; Aqua beside what was built last", () => {
    const later = [
      job("j_mira", 400, {card: wire("Old addresses keep working").id, member: "Mira", status: "asked", asked_at: "2026-12-05T09:44:00Z"}),
      job("j_kai", 401, {card: null, member: "Kai", title: "Read the filings", status: "at work", asked_at: "2026-12-05T09:39:00Z", delivered_at: "2026-12-05T09:40:00Z"})
    ]
    const view = village(pictured([...workspace.picture, ...later]), NOW)
    assert.deepEqual(view.crew.map((m) => [m.name, m.state, m.at, m.on]), [
      ["Kai", "at_work", null, "Read the filings"],
      ["Ada", "at_work", wire("Write the pages").id, "Write the pages"],
      ["Mira", "asked", wire("Old addresses keep working").id, "Old addresses keep working"],
      ["Lin", "free", null, ""]
    ])
    assert.equal(view.atWork, 2)
    assert.deepEqual(view.crew.map((m) => m.said), [
      `Kai, at work on Read the filings since ${at("09:40")}.`,
      `Ada, at work on Write the pages since ${at("09:07")}.`,
      "Mira, asked for Old addresses keep working, not started.",
      `Lin, free since ${at("09:14")}.`
    ])
    assert.equal(view.aqua, wire("Pick the theme").id)

    const scene = layout(view, 1280)
    const site = scene.things.find((p) => p.thing.card.title === "Write the pages")
    assert.deepEqual(site.crew.map(({member}) => member.name), ["Ada"])
    assert.ok(site.crew[0].at.x + site.crew[0].at.width <= site.at.x, "Ada stands before the site")
    assert.deepEqual(scene.things.find((p) => p.thing.card.title === "Old addresses keep working").crew.map(({member}) => member.name), ["Mira"])
    assert.deepEqual(scene.camps.flatMap((c) => c.crew.map(({member}) => member.name)), ["Kai", "Lin"])
    const house = scene.things.find((p) => p.thing.card.title === "Pick the theme")
    assert.deepEqual(house.aqua, {row: house.at.row, x: house.at.x + house.at.width, width: house.aqua.width})
    assert.equal(scene.camps.some((c) => c.aqua), false)
    // By the fire, which stands for no card, a member's label says they are
    // at work; at a thing, and free, it is their name.
    const label = (name, camp) => memberLabel(view.crew.find((m) => m.name === name), camp)
    assert.deepEqual([label("Kai", true), label("Lin", true), label("Mira", false)], ["Kai · at work", "Lin", "Mira"])
  })

  test("a member's colour is their name's alone: a new name sorting in moves no one's", () => {
    const view = village(pictured(workspace.picture), NOW)
    const before = new Map(view.crew.map((m) => [m.name, m.hue]))
    const after = village(pictured([...workspace.picture, job("j_abe", 400, {member: "Abe", status: "done", ended_at: "2026-12-05T09:00:00Z"})]), NOW)
    for (const member of after.crew.filter((m) => m.name !== "Abe")) assert.equal(member.hue, before.get(member.name), member.name)
    assert.equal(after.crew.find((m) => m.name === "Abe").hue, hueOf("Abe"))
  })

  test("a member the thread names at work with no job sent is at work by the fire, and nothing built leaves Aqua there too", () => {
    const own = {...OWN, revision: 300, at_work: ["Sol"]}
    const view = village(pictured([own, card("o", 301, {card_key: "C50", title: "Open one"})]), NOW)
    assert.deepEqual(view.crew.map((m) => [m.name, m.state, m.at]), [["Sol", "at_work", null]])
    assert.equal(view.aqua, null)
    const scene = layout(view, 720)
    assert.deepEqual(scene.camps.map((c) => [c.crew.map(({member}) => member.name), c.aqua !== null]), [[["Sol"], true]])
  })
})

// A thread of many cards: groups in groups, members at work, finished
// cards of several days, long titles and long names.
function many() {
  const own = {...OWN, revision: 300, at_work: ["Sol"], open_more: 0, closed_more: 0}
  const items = [own]
  let n = 301
  const add = (id, fields) => items.push(card(id, n++, {card_key: `C${n}`, title: `Card ${id}`, ...fields}))
  add("g", {card_kind: "group", title: "A group whose title runs on far past what its sign can hold"})
  add("g2", {card_kind: "group", inside: "g"})
  for (let i = 0; i < 6; i++) add(`in${i}`, {inside: i % 2 ? "g" : "g2"})
  add("hall", {card_kind: "group", stands: "done", mark: "done", closed_at: "2026-12-05T09:00:00Z"})
  for (let i = 0; i < 14; i++) add(`w${i}`, {inside: "hall", stands: "done", mark: "done", closed_at: "2026-12-05T08:00:00Z"})
  for (let i = 0; i < 30; i++) add(`o${i}`, {card_kind: ["task", "question", "note", "habit"][i % 4], waits: i % 4 === 1, question: "q", title: "x".repeat(i * 3)})
  for (let i = 0; i < 20; i++) add(`d${i}`, {stands: "done", mark: "done", closed_at: `2026-12-0${1 + (i % 5)}T10:00:00Z`})
  for (const [i, name] of ["Sol", "Astra", "A crew member whose name is long", "Kai", "Lin", "Mira", "Bea", "Cy", "Dee"].entries()) {
    items.push(job(`j${i}`, n++, {card: i < 3 ? "in0" : `o${i}`, member: name, status: i < 5 ? "at work" : "done", asked_at: "2026-12-05T09:00:00Z", delivered_at: "2026-12-05T09:01:00Z", ended_at: i < 5 ? null : "2026-12-05T09:30:00Z"}))
  }
  return village(pictured(items), NOW)
}

describe("the layout", () => {
  test("draws a picture pixel as 4 page pixels on a wide page, 3 on a middling one and 2 on a narrow one", () => {
    assert.deepEqual([2560, 1280, 1000, 999, 720, 640, 639, 390].map(scaleFor), [4, 4, 4, 3, 3, 3, 2, 2])
  })

  test("at every width, stands each thing once, in order, within the page, nothing over another; a narrow page has more streets, never a wider one", () => {
    const view = many()
    let streets = 0
    for (const width of [2560, 1280, 720, 500, 390]) {
      const scene = layout(view, width)
      assert.equal(scene.width, Math.floor(width / scene.scale), `${width}`)
      assert.deepEqual(scene.things.map((p) => p.thing.card.id), view.things.map((t) => t.card.id), `${width}: every thing, in order`)
      // Every slot, thing, member and Aqua stands within the street.
      const spots = [
        scene.gate,
        ...scene.things.flatMap((p) => [p.slot, p.at, ...p.crew.map((c) => c.at), ...(p.aqua ? [p.aqua] : [])]),
        ...scene.camps.flatMap((c) => [c.slot, ...c.crew.map((m) => m.at), ...(c.aqua ? [c.aqua] : [])])
      ]
      for (const spot of spots) assert.ok(spot.x >= MARGIN && spot.x + spot.width <= scene.width - MARGIN, `${width}: ${JSON.stringify(spot)}`)
      // Along each street, no two stand over each other, and the order runs
      // street by street.
      const along = [scene.gate, ...scene.things.flatMap((p) => [p.slot]), ...scene.camps.map((c) => c.slot)]
      for (let i = 1; i < along.length; i++) {
        const [a, b] = [along[i - 1], along[i]]
        assert.ok(b.row > a.row || (b.row === a.row && b.x >= a.x + a.width), `${width}: ${JSON.stringify(a)} then ${JSON.stringify(b)}`)
      }
      // Each member stands once: at a thing or by a fire.
      const standing = [...scene.things.flatMap((p) => p.crew), ...scene.camps.flatMap((c) => c.crew)].map(({member}) => member.name).sort()
      assert.deepEqual(standing, view.crew.map((m) => m.name).sort(), `${width}`)
      assert.equal(scene.height, scene.sky + 56 * scene.rows)
      assert.ok(scene.rows >= streets, `${width}: ${scene.rows} streets after ${streets}`)
      streets = scene.rows
    }
    assert.ok(streets > layout(view, 2560).rows)
  })

  test("a label is never wider than what it labels: a sign's and a member's are cut, and a thing's slot holds its words", () => {
    const view = many()
    assert.equal(view.things[0].label, "A group whose title r…")
    for (const width of [1280, 390]) {
      const scene = layout(view, width)
      // A thing's label on the page is its own, cut further on a narrow page.
      const most = scene.scale === 2 ? NARROW_COLUMNS : TITLE_COLUMNS
      for (const p of scene.things) {
        assert.equal(p.label, p.thing.look === "sign" ? p.thing.label : bounded(p.thing.label, most), `${width}: ${p.thing.card.id}`)
        assert.ok(p.at.width * scene.scale >= Math.min(labelWidth(p.label), (scene.width - 2 * MARGIN - 4 * p.thing.yards.length) * scene.scale), `${width}: ${p.label}`)
      }
      const long = [...scene.things.flatMap((p) => p.crew), ...scene.camps.flatMap((c) => c.crew)].find(({member}) => member.name.length > 20)
      assert.ok(long.at.width * scene.scale >= labelWidth("A crew member…", true))
      for (const {member, at} of scene.camps.flatMap((c) => c.crew)) assert.ok(at.width * scene.scale >= labelWidth(memberLabel(member, true), true), `${width}: ${member.name} by the fire`)
    }
  })

  test("fences each open group's yard around its things, street by street: one start and one end, an inner yard within its outer one", () => {
    const view = many()
    for (const width of [2560, 720, 390]) {
      const scene = layout(view, width)
      for (const yard of ["g", "g2"].map((id) => view.things.find((t) => t.card.id === id).card.id)) {
        const pieces = scene.fences.filter((f) => f.yard === yard)
        assert.equal(pieces.filter((f) => f.start).length, 1, `${width}: ${yard} starts once`)
        assert.equal(pieces.filter((f) => f.end).length, 1, `${width}: ${yard} ends once`)
        for (const p of scene.things.filter((p) => p.thing.yards.includes(yard))) {
          assert.ok(pieces.some((f) => f.row === p.slot.row && f.from <= p.slot.x && f.to >= p.slot.x + p.slot.width), `${width}: ${p.thing.card.id} inside ${yard}`)
        }
        assert.deepEqual([...new Set(pieces.map((f) => f.depth))], [yard === view.things[0].card.id ? 0 : 1])
      }
    }
  })

  test("the sky holds the heading over it", () => {
    const view = many()
    assert.equal(layout(view, 1280, 0).sky, 64)
    assert.equal(layout(view, 390, 160).sky, Math.ceil(160 / 2) + 18)
  })

  test("the scene is as tall as the window: what the streets leave is sky above them and ground below, the foot kept under the last street, and a village taller than the window is its own height", () => {
    const few = village(pictured(), NOW)
    const bare = layout(few, 1440)
    assert.deepEqual([bare.height, bare.ground], [bare.sky + 56 * bare.rows, 0])
    const filled = layout(few, 1440, 80, {height: 900, foot: 160, heading: 400})
    assert.equal(filled.scale, 4)
    assert.equal(filled.height, Math.floor(900 / 4))
    assert.equal(filled.height, filled.sky + 56 * filled.rows + filled.ground)
    const spare = filled.height - (SKY + 56 * filled.rows + 40)
    assert.ok(spare > 0)
    assert.equal(filled.sky, SKY + Math.round(spare * SKY_SHARE))
    assert.ok(filled.ground >= 160 / 4, "the strip and the screen's foot lie over ground, under the last street")
    assert.deepEqual(filled.clear, {width: 100, height: 22})
    // No tree stands in the foot, where the strip's words are read.
    assert.equal(filled.foot, 40)
    assert.match(read("src/paint.ts"), /ty < g \+ scene\.ground - scene\.foot;/)
    assert.deepEqual(filled.things.map((p) => p.at), bare.things.map((p) => p.at))
    // Taller than the window: its own height, the foot under it.
    const tall = layout(many(), 390, 0, {height: 600, foot: 150, heading: 0})
    assert.equal(tall.height, tall.sky + 56 * tall.rows + 75)
    assert.ok(tall.height * tall.scale > 600)
    // The sky's stars keep out of the corner the heading stands over, and
    // the page stands on the ground's colour to its end.
    assert.match(read("src/paint.ts"), /if \(sx < scene\.clear\.width && sy < scene\.clear\.height\) continue;/)
    assert.match(page(), /height: `max\(100vh, \$\{scene\.height \* S\}px\)`/)
    assert.match(read("src/index.css"), /:root \{[^}]*background: var\(--v-grass\);/)
  })

  test("an empty thread draws the gate, the fire and Aqua by it", () => {
    const scene = layout(village(pictured([{...OWN, revision: 300, at_work: []}]), NOW), 390)
    assert.deepEqual([scene.things.length, scene.camps.length, scene.camps[0].aqua !== null, scene.rows], [0, 1, true, 1])
    assert.equal(scene.camps[0].slot.x, MARGIN + 28 + GAP)
  })
})

describe("the acts", () => {
  test("a question is answered, an open card edited or dismissed, each one act; a refused one is said in its words", async () => {
    const {cyfr, calls, answers} = sdk()
    const view = village(pictured(), NOW)
    const question = thingOf(view, "Where should it run?").card
    const site = thingOf(view, "Write the pages").card
    assert.equal(await answerCard(cyfr, question, {picked: [1], words: " soon "}), null)
    assert.equal(await answerCard(cyfr, question, BLANK), "Pick a choice or write an answer first")
    assert.equal(await dismissCard(cyfr, site), null)
    const edit = openEdit(site)
    assert.equal(await saveEdit(cyfr, edit, {title: "Write the four pages", text: site.text}), null)
    assert.equal(await saveEdit(cyfr, edit, {title: "Again", text: site.text}), undefined)
    assert.equal(await saveEdit(cyfr, openEdit(site), {title: site.title, text: site.text}), null)
    answers.push({outcome: "refused", reason: "rate_limited", at: 0})
    assert.equal(await dismissCard(cyfr, site), "Too many at once: try again in a minute")
    answers.push({outcome: "refused", reason: "rate_limited", at: 0})
    assert.equal(await answerCard(cyfr, question, {picked: [0], words: ""}), "Too many at once: try again in a minute")
    // A finished card is never dismissed from here.
    assert.equal(await dismissCard(cyfr, thingOf(view, "Pick the theme").card), null)
    assert.deepEqual(calls.card, [
      [{card: question.id, act: "answer", question: wire("Where should it run?").question, picked: [1], words: "soon"}],
      [{card: site.id, act: "dismiss"}],
      [{card: site.id, act: "change", set: {title: "Write the four pages"}, base: wire("Write the pages").revision}],
      [{card: site.id, act: "dismiss"}],
      [{card: question.id, act: "answer", question: wire("Where should it run?").question, picked: [0]}]
    ])
  })
})

describe("the family's rules", () => {
  test("the daily thread is headed by its day as a person writes it, the day its title names or else today's in the person's zone; any other thread by its title", () => {
    const daily = {kind: "daily", id: "daily", title: "2026-12-18"}
    assert.equal(heading(daily, "2026-12-18", NOW, ZONE), day("2026-12-18"))
    assert.equal(heading(daily, "", NOW, ZONE), day("2026-12-18"))
    // No day named: today's, in the person's zone, not the frame's.
    const late = Date.parse("2026-12-05T23:30:00Z")
    assert.equal(heading({...daily, title: "Today"}, "", late, "UTC"), day("2026-12-05"))
    assert.equal(heading({...daily, title: "Today"}, "", late, "Asia/Singapore"), day("2026-12-06"))
    assert.doesNotMatch(heading(daily, "2026-12-18", NOW, ZONE), /\d{4}-\d{2}-\d{2}/)
    assert.equal(heading({kind: "workspace", id: "t", title: "Move the blog"}, "", NOW, ZONE), "Move the blog")
    assert.equal(heading({kind: "shared", id: "t", title: "Trip"}, "Trip to Lisbon", NOW, ZONE), "Trip to Lisbon")
    const view = village(pictured([{...vector.bindings.daily.picture.find((it) => it.id === "daily"), revision: 900}], {kind: "daily", id: "daily", title: ""}), NOW)
    assert.equal(view.title, day("2026-12-05"))
  })

  test("a card is marked Needs you while it waits, Answered once answered and still open, Done or Dropped once finished, and not at all while it is simply open", () => {
    const own = {...OWN, revision: 300, at_work: []}
    const view = village(pictured([
      own,
      card("w", 301, {title: "Waits", card_kind: "question", waits: true, question: "q", asks: "one", choices: ["Yes", "No"]}),
      card("a", 302, {title: "Answered", card_kind: "question", choices: ["Yes", "No"], answer: {picked: ["No"], words: "not yet"}}),
      card("o", 303, {title: "Open"}),
      card("n", 304, {title: "Note", card_kind: "note"}),
      card("d", 305, {title: "Done", stands: "done", mark: "done", closed_at: "2026-12-05T09:00:00Z"}),
      card("x", 306, {title: "Dropped", stands: "dropped", mark: "dropped", closed_at: "2026-12-05T09:00:00Z"})
    ]), NOW)
    assert.deepEqual(view.things.map((t) => [t.card.title, t.card.mark]), [["Waits", "Needs you"], ["Answered", "Answered"], ["Open", ""], ["Note", ""], ["Done", "Done"], ["Dropped", "Dropped"]])
    const answered = thingOf(view, "Answered").card
    assert.deepEqual([answered.choices, answered.words], [[{label: "Yes", picked: false}, {label: "No", picked: true}], "not yet"])
    // The card shows what was answered: the choice picked marked, the words quoted.
    assert.match(page(), /className=\{picked \? "chip picked" : "chip"\}>\s*\{picked && "✓ "\}/)
    assert.match(page(), /\{card\.words && <q className="said">\{card\.words\}<\/q>\}/)
    assert.match(page(), /\{card\.mark && <span className=\{card\.waits \? "mark waits" : "mark"\}>\{card\.mark\}<\/span>\}/)
    assert.doesNotMatch(page() + read("src/model.ts"), /\bClear\b|(card|inner)\.key\b|card_key/)
  })

  test("a card that asks one is answered by one press on a choice, with the words the box holds; one that asks many keeps its picks for Send", async () => {
    const {cyfr, calls, answers} = sdk()
    const view = village(pictured(), NOW)
    const one = thingOf(view, "Where should it run?").card
    assert.equal(one.asks, "one")
    assert.equal(await chooseCard(cyfr, one, BLANK, 1), null)
    assert.equal(await chooseCard(cyfr, one, {picked: [0], words: " on Friday "}, 2), null)
    answers.push({outcome: "refused", reason: "not_found", at: 0})
    assert.equal(await chooseCard(cyfr, one, BLANK, 0), "This card is gone")
    assert.deepEqual(calls.card, [
      [{card: one.id, act: "answer", question: one.question, picked: [1]}],
      [{card: one.id, act: "answer", question: one.question, picked: [2], words: "on Friday"}],
      [{card: one.id, act: "answer", question: one.question, picked: [0]}]
    ])
    // The page: one press sends on a card that asks one, a press picks on any
    // other; one answer is on its way at a time, said on the form.
    assert.match(page(), /onClick=\{\(\) => \(one \? send\(\(\) => chooseCard\(cyfr, card, draft, index\)\) : setDraft\(pick\(draft, card, index\)\)\)\}/)
    assert.match(page(), /const one = card\.asks === "one";/)
    assert.match(page(), /if \(answering\) return;/)
    assert.match(page(), /\{answering \? "Sending…" : "Send"\}/)
    // Send stands only where it is needed: once words are typed on a card
    // that asks one of its choices, always on any other.
    assert.match(page(), /\{\(!one \|\| card\.choices\.length === 0 \|\| draft\.words\.trim\(\) !== ""\) && \(\s*<div className="a">\s*<button type="button" className="btn primary" aria-disabled=\{answering\} onClick=\{answer\}>/)
    // A control that sends stays enabled while an answer is on its way, so
    // the focus stays in the card and Escape still closes it.
    assert.doesNotMatch(page(), /\sdisabled=/)
  })

  test("an answer on its way is the one shown: no other choice is picked and no other word written until it comes back, and a refused one leaves the draft", () => {
    const sent = {picked: [0], words: "the short ones"}
    assert.equal(model.redraft(sent, {picked: [0, 1], words: "the short ones"}, true), sent)
    assert.equal(model.redraft(sent, {...sent, words: "all of them"}, true), sent)
    const next = {picked: [0, 1], words: "the short ones"}
    assert.equal(model.redraft(sent, next, false), next)
    const form = page()
    assert.match(form, /const setDraft = \(next: Draft\) => setShown\(\(held\) => keepDraft\(card, redraft\(held, next, answering\)\)\);/)
    assert.match(form, /readOnly=\{answering\}/)
    // Every change of the draft goes through it.
    assert.doesNotMatch(form.replace(/const setDraft = .*\n/, ""), /setShown\(/)
  })

  test("the heading's count of what waits opens the waiting question's card, the next press the next one's", () => {
    const body = page().match(/const toWaiting = \(\) => \{([\s\S]*?)\n  \};/)[1]
    assert.match(body, /const card = waiting\[nextWait\.current % waiting\.length\];/)
    assert.match(body, /setOpened\(\{ thing: card \}\);/)
    assert.match(page(), /<button type="button" className="go" onClick=\{toWaiting\}>/)
  })

  test("every colour is a role with a light and a dark value: the stylesheet opens with the family's roles, none is written outside that block, in the painting or on the page, and the scene is painted again when the scheme turns", () => {
    const css = read("src/index.css")
    const block = css.match(/^:root \{[\s\S]*?\n\}/)[0]
    assert.ok(css.startsWith(":root {\n  /* Every colour is a role with a light and a dark value, `light-dark(light, dark)`."))
    const family = ["base", "raised", "overlay", "accent", "accent-2", "t1", "t2", "t3", "line", "ok", "bad", "warn", "info", "wait", "wait-ground", "on-accent", "shade", "sheen"]
    assert.deepEqual([...block.matchAll(/^ {2}--([\w-]+):/gm)].map((m) => m[1]).slice(0, family.length), family)
    assert.match(block, /color-scheme: light dark;/)
    // Every role has two values.
    const declared = [...block.matchAll(/^ {2}(--[\w-]+): (.*);$/gm)]
    assert.ok(declared.length > 100)
    for (const [, name, value] of declared) assert.match(value, /^light-dark\((#[0-9a-f]{6}|rgb\([\d. /]+\)), (#[0-9a-f]{6}|rgb\([\d. /]+\))\)$/, name)
    // No colour outside the block: not in the rest of the stylesheet, the
    // painting or the page.
    const colour = /#[0-9a-fA-F]{3,8}\b|\brgba?\(|\bhsla?\(|\boklch\(|:\s*(white|black|red|green|blue|gray|grey|orange|yellow)\b/
    for (const [name, body] of [["index.css", css.slice(block.length)], ["paint.ts", read("src/paint.ts")], ["Village.tsx", page()]]) {
      assert.doesNotMatch(body.replace(/&#\w+;/g, ""), colour, name)
    }
    // The painting's roles are exactly the stylesheet's `--v-` roles.
    const painted = [...read("src/paint.ts").match(/export const ROLES = \[([\s\S]*?)\] as const;/)[1].matchAll(/"([\w-]+)"/g)].map((m) => m[1])
    assert.deepEqual(declared.map(([, name]) => name).filter((name) => name.startsWith("--v-")), painted.map((role) => `--v-${role}`))
    for (const role of read("src/paint.ts").slice(read("src/paint.ts").indexOf("export type Pen")).matchAll(/"((?:[a-z]+-)*[a-z]+(?:-\d)?(?:-[a-z]+)?)"/g)) {
      if (["at_work", "house", "site", "hall", "lamp", "board", "rubble", "hut", "sign", "open", "done", "2d"].includes(role[1])) continue
      assert.ok(painted.includes(role[1]), `${role[1]} is a role`)
    }
    // Day and night differ where the scene does: the sky, the ground, the moon that is a sun.
    for (const role of ["--v-sky-1", "--v-grass", "--v-moon", "--v-hill-far", "--v-road"]) {
      const [, light, dark] = block.match(new RegExp(`${role}: light-dark\\((.*?), (.*?)\\);`))
      assert.notEqual(light, dark, role)
    }
    // The page reads each role as it stands and paints again when the scheme turns.
    assert.match(page(), /probe\.style\.color = `var\(--v-\$\{role\}\)`;\s*ink\[role\] = getComputedStyle\(probe\)\.color;/)
    assert.match(page(), /window\.matchMedia\("\(prefers-color-scheme: light\)"\);\s*scheme\.addEventListener\("change", again\);/)
    assert.match(page(), /root\.observe\(document\.documentElement, \{ attributes: true, attributeFilter: \["style", "class"\] \}\);/)
    assert.match(page(), /pen\.fillStyle = ink\[role\];/)
  })

  test("nothing is smaller than 12px, a label's measure is its font's, and a press is 32px tall, 40px on a phone", () => {
    const css = read("src/index.css")
    const sizes = [...css.matchAll(/font(?:-size)?: [^;]*?(\d+(?:\.\d+)?)px/g)].map((m) => Number(m[1]))
    assert.ok(sizes.length > 10)
    assert.deepEqual(sizes.filter((size) => size < 12), [])
    assert.match(css, /:root \{[^}]*font-size: 14px;/)
    assert.match(css, /\.hud h1 \{[^}]*font-size: 22px;/)
    assert.match(css, /\.lab \{[^}]*height: 20px;[^}]*padding: 4px 6px;[^}]*font: 600 12px\/1 ui-monospace/)
    assert.deepEqual(model.LABEL, {column: 7.6, sides: 14, height: 20, square: 12})
    assert.match(css, /\.btn \{[^}]*min-height: 32px;[^}]*font-size: 13px;/)
    assert.match(css, /@media \(max-width: 600px\) \{\s*\.btn,\s*\.pop input \{\s*min-height: 40px;/)
  })
})

// The shared thread of the wire's vector, as the SDK's tests read it: a
// canvas's open on a chat of several people.
const SHARED = fixture.shared.handshake.valid[0].reply.canvas.thread

describe("a shared thread", () => {
  test("is drawn as a workspace thread is, under the chat's title", () => {
    assert.equal(SHARED.kind, "shared")
    assert.deepEqual(bound(EMPTY, SHARED).thread, {kind: "shared", id: SHARED.id, title: SHARED.title})
    const items = workspace.picture.map((it) => (it.kind === "thread" ? {...it, id: SHARED.id, title: SHARED.title, at_work: []} : it))
    const view = village(pictured(items, SHARED), NOW)
    assert.equal(view.title, SHARED.title)
    assert.deepEqual(drawn(view), drawn(village(pictured(), NOW)))
    assert.equal(village(bound(EMPTY, SHARED), NOW).title, SHARED.title)
  })

  test("an empty board there says to ask Aqua for a card, as no card is added by hand and no Aqua writes one unasked", () => {
    assert.match(page(), /\{empty && \(\s*<div className="none">\s*<p>\{emptyWords\(state\.thread\)\}<\/p>\s*\{asksAqua\(state\.thread\) && \(/)
    assert.doesNotMatch(page(), /Aqua writes them here as you talk/)
    assert.equal(model.emptyWords(bound(EMPTY, SHARED).thread), "No cards yet. Ask your Aqua to add one.")
    assert.equal(model.asksAqua(bound(EMPTY, SHARED).thread), false)
    // A thread of the person's own says one calm line and offers Aqua,
    // whose panel the press opens.
    for (const thread of [{kind: "workspace", id: "t", title: "T"}, {kind: "daily", id: "daily", title: ""}]) {
      assert.equal(model.emptyWords(thread), "Nothing here yet. Ask Aqua for something and its cards show here.")
      assert.equal(model.asksAqua(thread), true)
    }
    const {cyfr, calls} = sdk()
    model.askAqua(cyfr)
    assert.deepEqual(calls.settings, [["aqua", null]])
    assert.match(page(), /onClick=\{\(\) => askAqua\(cyfr\)\}>\s*Ask Aqua/)
  })
})

describe("a change's base", () => {
  const first = card("vb_based", 1, {title: "Book the ferry", text: "Before Friday"})
  const later = {...first, text: "Before Thursday", revision: 2}
  const at = (...items) => village(pictured([...workspace.picture, ...items]), NOW).things.find((t) => t.card.id === "vb_based").card

  test("an Edit begun on revision 1 saves with base 1 after revision 2 arrived; a stale answer keeps it open on the person's words, now on revision 2, to save again or cancel", async () => {
    const {cyfr, calls, answers} = sdk()
    const edit = openEdit(at(first))
    assert.equal(edit.base, 1)
    assert.equal(at(first, later).text, "Before Thursday")
    // Before the person saves, the Edit says the card changed.
    assert.equal(model.editNote(edit, at(first, later)), model.CHANGED)
    assert.equal(model.CHANGED, "This card changed while you were typing; it now reads as shown above. Your words stay here until you save or cancel.")
    assert.equal(model.editNote(edit, at(first)), null)
    const values = {title: "Book the early ferry", text: "Before Friday"}
    answers.push({outcome: "refused", reason: "stale", at: 0, revision: 2})
    // Nothing to say where the person pressed: the Edit's own line says it.
    assert.equal(await saveEdit(cyfr, edit, values), undefined)
    assert.deepEqual(calls.card, [[{card: "vb_based", act: "change", set: {title: "Book the early ferry"}, base: 1}]])
    // Told, the person saves again over revision 2.
    assert.equal(edit.base, 2)
    assert.equal(model.editNote(edit, at(first, later)), model.UNSAVED)
    assert.equal(model.UNSAVED, "Not saved: this card changed while you were typing; it now reads as shown above. Save again to replace it with your words.")
    // What saving again replaces stands above the person's words.
    assert.deepEqual(model.standing(edit, at(first, later)), {title: "Book the ferry", text: "Before Thursday"})
    assert.equal(model.standing(edit, at(first)), null)
    assert.equal(await saveEdit(cyfr, edit, values), null)
    assert.deepEqual(calls.card[1], [{card: "vb_based", act: "change", set: {title: "Book the early ferry"}, base: 2}])
    // Only a Save that stands closes Edit, and the open Edit says what changed.
    assert.match(page(), /if \(words === undefined\) return;\s*(?:\/\/[^\n]*\n\s*)*if \(words === null\) stop\(\);\s*else say\(words\);/)
    assert.match(page(), /\{editNote\(edit, card\) && <p className="reason">\{editNote\(edit, card\)\}<\/p>\}/)
    assert.match(page(), /const now = edit && standing\(edit, card\);/)
    assert.match(page(), /<div className="edit">\s*\{now && \(\s*<p>\s*Now on the card: <b>\{now\.title\}<\/b>\s*\{now\.text && ` · \$\{now\.text\}`\}\s*<\/p>\s*\)\}\s*<input/)
  })

  test("a Save refused stale before the card as it now stands is drawn offers no second Save until it is, and says the card is on its way", async () => {
    const {cyfr, answers} = sdk()
    const edit = openEdit(at(first))
    answers.push({outcome: "refused", reason: "stale", at: 0, revision: 2})
    assert.equal(await saveEdit(cyfr, edit, {title: "Book the early ferry", text: "Before Friday"}), undefined)
    // Revision 2 is not drawn yet: nothing stands above the words, and no Save.
    assert.equal(model.standing(edit, at(first)), null)
    assert.equal(model.saveable(edit, at(first)), false)
    assert.equal(model.editNote(edit, at(first)), model.COMING)
    assert.equal(model.COMING, "Not saved: this card changed while you were typing. The card as it now stands is on its way, and Save comes back once it is shown above.")
    // Drawn: it stands above the words, the line says a second Save replaces it, and Save is offered.
    assert.deepEqual(model.standing(edit, at(first, later)), {title: "Book the ferry", text: "Before Thursday"})
    assert.equal(model.editNote(edit, at(first, later)), model.UNSAVED)
    assert.equal(model.saveable(edit, at(first, later)), true)
    // The page offers Save only when saveable.
    assert.match(page(), /\{saveable\(edit, card\) && \(\s*<button type="button" className="btn primary" onClick=\{save\}>/)
    assert.doesNotMatch(page(), /setSending|!sending/)
  })

  test("an Edit whose card is finished, dismissed or deleted on another screen stays with the person's words to copy and says why, with no Save; an accepted Save closes its own Edit alone", async () => {
    let edits = model.beginEdit(new Map(), at(first))
    const {edit} = edits.get("vb_based")
    edits = model.keepWords(edits, edit, {title: "Book the early ferry", text: "Before Friday"})
    const openIds = (items) => village(pictured([...workspace.picture, ...items]), NOW).things.filter((t) => t.card.stands === "open").map((t) => t.card.id)
    // Still open: nothing is left.
    assert.deepEqual(model.leftEdits(edits, openIds([first])), [])
    // Finished: no longer open.
    const [finished] = model.leftEdits(edits, openIds([first, {...first, revision: 2, stands: "done", closed_at: "2026-12-05T09:40:00Z"}]))
    assert.deepEqual(finished.values, {title: "Book the early ferry", text: "Before Friday"})
    // Dismissed or deleted: gone from the picture.
    assert.equal(model.leftEdits(edits, openIds([])).length, 1)
    assert.equal(model.GONE, "This card was finished or removed, so your change can't be saved to it. Your words stay here to copy.")
    // An accepted Save closes its Edit and not a later one of the same card.
    assert.equal(model.endEdit(edits, edit).get("vb_based"), undefined)
    const again = model.beginEdit(model.endEdit(edits, edit), at(first))
    assert.equal(model.endEdit(again, edit), again)
    // The page holds the Edits above the things; CardBody keeps none of its
    // own and draws none on a finished card; the heading draws each left one.
    assert.match(page(), /const \[edits, setEdits\] = useState<Edits>\(\(\) => new Map\(\)\);/)
    assert.match(page(), /editing=\{edits\.get\(placed\.thing\.card\.id\) \?\? null\}\s*setEdits=\{setEdits\}/)
    assert.doesNotMatch(page(), /useState<Edit /)
    assert.match(page(), /const edit = open \? \(editing\?\.edit \?\? null\) : null;/)
    assert.match(page(), /const gone = leftEdits\(\s*edits,\s*view\.things\.filter\(\(thing\) => thing\.card\.stands === "open"\)\.map\(\(thing\) => thing\.card\.id\),\s*\);/)
    assert.match(page(), /\{gone\.map\(\(open\) => \(\s*<LeftEdit key=\{open\.edit\.card\} open=\{open\} close=\{\(\) => setEdits\(\(held\) => endEdit\(held, open\.edit\)\)\} \/>/)
    const drawn = page().slice(page().indexOf("function LeftEdit("), page().indexOf("function Prose("))
    assert.match(drawn, /<input aria-label="Title" readOnly value=\{open\.values\.title\} \/>/)
    assert.match(drawn, /<textarea aria-label="Text" rows=\{3\} readOnly value=\{open\.values\.text\} \/>/)
    assert.match(drawn, /<p className="reason">\{GONE\}<\/p>/)
    assert.doesNotMatch(drawn, /Save/)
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
    const note = village(pictured([...workspace.picture, card("vb_links", 7, {title: "Ferry", text: TEXT})]), NOW).things.find((t) => t.card.id === "vb_links").card
    const {cyfr, calls, answers} = sdk()
    assert.equal(await openLink(cyfr, note, "https://ferry.example/book?day=fri"), null)
    answers.push({outcome: "refused", reason: "not_found"}, {outcome: "cancelled"})
    assert.equal(model.linkWords(await openLink(cyfr, note, "https://cyfr.example/visit/shr_trip"), note), model.LINK_REFUSED)
    assert.equal(model.linkWords(await openLink(cyfr, note, "https://ferry.example/book?day=fri"), note), LINK_NOT_OPENED)
    assert.deepEqual(calls.openLink, [
      ["vb_links", 7, "https://ferry.example/book?day=fri"],
      ["vb_links", 7, "https://cyfr.example/visit/shr_trip"],
      ["vb_links", 7, "https://ferry.example/book?day=fri"]
    ])
    assert.match(page(), /function Prose\([\s\S]*prose\(card\.text, cyfr\.links\(card\.text\)\)[\s\S]*<button key=\{index\} type="button" className="link" onClick=\{\(\) => openLink\(cyfr, card, piece\.link\)\.then\(setMissed\)\}>/)
    assert.match(page(), /\{card\.text && <Prose card=\{card\} \/>\}/)
    assert.doesNotMatch(page(), /<p>\{card\.text\}<\/p>/)
  })
  test("a link CYFR did not open says what is true: the card changed since it was drawn, or the link, still on it, is not one a card opens", async () => {
    const note = village(pictured([...workspace.picture, card("vb_links", 7, {title: "Ferry", text: TEXT})]), NOW).things.find((t) => t.card.id === "vb_links").card
    const {cyfr, answers} = sdk()
    answers.push({outcome: "refused", reason: "not_found"}, {outcome: "refused", reason: "not_found"})
    // A visit address still on the card at the revision the page holds.
    assert.equal(model.linkWords(await openLink(cyfr, note, "https://cyfr.example/visit/shr_trip"), note), model.LINK_REFUSED)
    // A card the page holds newer by the time the answer came.
    const missed = await openLink(cyfr, note, "https://cyfr.example/visit/shr_trip")
    assert.equal(model.linkWords(missed, {...note, revision: note.revision + 1}), LINK_GONE)
    assert.equal(model.LINK_REFUSED, "This link can't be opened from a card")
    assert.equal(LINK_GONE, "This card just changed: press the link again if it is still there")
  })
  test("a link refused before the card's newer picture is drawn says the card changed once that picture is drawn, with no second press", async () => {
    const at = (revision, title) => village(pictured([...workspace.picture, card("vb_links", revision, {title, text: TEXT})]), NOW).things.find((t) => t.card.id === "vb_links").card
    const note = at(7, "Ferry")
    const {cyfr, calls, answers} = sdk()
    // A title-only change made revision 8; the page still draws 7 when CYFR's refusal comes.
    answers.push({outcome: "refused", reason: "not_found"})
    const missed = await openLink(cyfr, note, "https://ferry.example/book?day=fri")
    assert.deepEqual(missed, {revision: 7, refused: true})
    assert.equal(model.linkWords(missed, note), model.LINK_REFUSED)
    // Revision 8 is drawn: the same press's line says the card changed.
    assert.equal(model.linkWords(missed, at(8, "The ferry")), LINK_GONE)
    assert.equal(calls.openLink.length, 1)
    // The page reads the line against the card it draws, not as the answer came.
    const drawn = page().slice(page().indexOf("function Prose("), page().indexOf("function CardBody("))
    assert.match(drawn, /\{missed !== null && \(\s*<p className="reason" role="status">\s*\{linkWords\(missed, card\)\}\s*<\/p>\s*\)\}/)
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

describe("the manifest", () => {
  test("is the village at 1.4.1, reading the thread's cards alone, with an answer, a dismissal and a change of a card's words its only acts", () => {
    const m = manifest()
    assert.equal(m.name, "village")
    assert.equal(m.version, "1.4.1")
    assert.equal(m.type, undefined)
    const block = m.tincture
    assert.deepEqual(Object.keys(block).sort(), ["build", "canvas", "entry", "icon", "tagline"])
    assert.deepEqual(Object.keys(block.canvas).sort(), ["acts", "data"])
    assert.deepEqual(block.canvas.data, [CARDS])
    assert.deepEqual(block.canvas.acts, ["answer.words", "dismiss", "change.words"])
  })

  test("declares no feed, preference or params, and the page asks the SDK for nothing but its stream, its card acts and a card's links", () => {
    const block = manifest().tincture
    for (const key of ["feeds", "prefs", "chrome", "widgets", "params"]) {
      assert.equal(block[key], undefined, key)
      assert.equal(block.canvas[key], undefined, key)
    }
    const sdkType = read("src/model.ts").match(/export interface Sdk \{([\s\S]*?)\n\}/)[1]
    assert.deepEqual([...sdkType.matchAll(/^ {2}(?:readonly )?(\w+)[(:]/gm)].map((m) => m[1]), ["on", "stream", "thread", "card", "links", "openLink", "settings", "ready"])
    assert.match(read("src/cyfr.d.ts"), /declare const cyfr: import\("\.\/model"\)\.Sdk;/)
    // The page calls the SDK at its start and in a press's handler; while it
    // draws, it reads a card's text's links alone.
    const calls = [...page().matchAll(/(\w+)\(cyfr\b/g)].map((m) => m[1])
    assert.deepEqual([...new Set(calls)].sort(), ["answerCard", "askAqua", "chooseCard", "dismissCard", "openLink", "saveEdit", "start"])
    assert.deepEqual([...new Set([...page().matchAll(/\bcyfr\.(\w+)\(/g)].map((m) => m[1]))], ["links"])
    assert.doesNotMatch(read("src/model.ts") + read("src/paint.ts") + page(), /\b(request|grant|press)\(/)
    // Its one use of CYFR's own pages is Aqua's panel, from an empty village.
    assert.deepEqual([...(read("src/model.ts") + page()).matchAll(/\bsettings\(([^)]*)\)/g)].map((m) => m[1]), ["page: string, ref?: string | null", '"aqua"'])
  })
})

describe("the sources", () => {
  test("set no markup and reach no other origin", () => {
    const pages = files(new URL("src/", VERSION)).concat([new URL("index.html", VERSION)])
    assert.ok(pages.some((file) => file.pathname.endsWith("/Village.tsx")))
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

  test("move only when the person allows motion, and cut a label rather than let it pass what it labels", () => {
    assert.match(page(), /matchMedia\("\(prefers-reduced-motion: reduce\)"\)/)
    assert.match(read("src/index.css"), /\.lab \{[^}]*white-space: nowrap;[^}]*overflow: hidden;[^}]*text-overflow: ellipsis;/)
    assert.equal([...page().matchAll(/maxWidth: at\.width \* S - 2/g)].length, 2)
  })

  test("its dependencies are exactly the react template's, and its lockfile's root names the same", () => {
    const template = reactTemplatePackages()
    const pkg = JSON.parse(read("package.json"))
    assert.equal(pkg.name, "village")
    assert.deepEqual(pkg.dependencies, template.dependencies)
    assert.deepEqual(pkg.devDependencies, template.devDependencies)
    const lock = JSON.parse(read("package-lock.json"))
    assert.equal(lock.name, "village")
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
  test("says it is not known whether the change was saved, and to check the card before trying again", async () => {
    const {cyfr, answers} = sdk()
    answers.push({outcome: "refused", reason: "uncertain"})
    assert.equal(await dismissCard(cyfr, thingOf(village(pictured(), NOW), "Write the pages").card), "No answer came, so it is not known whether your change was saved: check the card before trying again")
  })
})

test("the page ends clear of the dock and Aqua's icon, which float over the screen's foot", () => {
  endsClear(read("src/index.css"), "\\.strip", 1)
})
