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
  answerCard,
  bound,
  canvas,
  dismissCard,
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
  status,
  SYSTEM,
  village
} from "../../../../../seed/entries/local/t/village/1.3.0/src/model.ts"
import * as model from "../../../../../seed/entries/local/t/village/1.3.0/src/model.ts"

const VERSION = new URL("../../../../../seed/entries/local/t/village/1.3.0/", import.meta.url)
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
  const calls = {ready: 0, card: [], openLink: []}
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
const keyed = (view) => view.things.map((t) => [t.card.key, t.look, t.label])
const thingOf = (view, key) => view.things.find((t) => t.card.key === key)

describe("the stream", () => {
  test("is the thread's cards and how the CYFR stands, read by the vector's envelope, each opened once; ready() follows both opens, refused ones too", async () => {
    assert.equal(vector.stream, CARDS)
    assert.equal(vector.envelope.key, "id")
    assert.deepEqual(vector.envelope.reread, ["reset"])
    const state = pictured()
    assert.equal(fold(state, {id: THREAD, kind: "reset", revision: 900, at: "2026-12-05T10:00:00Z"}, 900), state)

    const opened = sdk()
    const states = []
    const stop = start(opened.cyfr, (s) => states.push(s))
    assert.deepEqual(opened.opens.map((o) => [o.name, o.subject]), [[CARDS, null], [SYSTEM, null]])
    assert.equal(opened.calls.ready, 0)
    opened.opens[0].accept()
    await settle()
    assert.equal(opened.calls.ready, 0)
    opened.opens[1].accept()
    await settle()
    assert.equal(opened.calls.ready, 1)
    for (const it of workspace.picture) opened.opens[0].send(CARDS, it)
    opened.opens[0].send("snapshot")
    opened.opens[1].send(SYSTEM, {kind: "changed", crew: ["Ada"]})
    assert.equal(states.at(-1).told, true)
    assert.equal(village(states.at(-1), NOW).title, "Move the blog")
    assert.deepEqual(village(states.at(-1), NOW).crew.map((m) => m.name), ["Ada"])
    // A status no longer granted names no crew: every member seen is drawn.
    opened.opens[1].send("denied")
    assert.equal(states.at(-1).system, null)
    assert.deepEqual(village(states.at(-1), NOW).crew.map((m) => m.name).sort(), ["Ada", "Lin"])
    stop()

    const refused = sdk()
    const later = []
    start(refused.cyfr, (s) => later.push(s))
    refused.opens[0].refuse(new Error("This canvas may not read the thread's cards."))
    refused.opens[1].refuse(new Error("This canvas may not read how your CYFR stands."))
    await settle()
    assert.equal(refused.calls.ready, 1)
    assert.equal(later.at(-1).refusal, "This canvas may not read the thread's cards.")
    assert.equal(refused.opens.length, 2)
  })
})

describe("what stands", () => {
  test("is each card by its order, an open group as its yard's sign with its cards after it, each by its look and with its state in words", () => {
    const view = village(pictured(), NOW)
    assert.deepEqual(keyed(view), [
      ["C1", "sign", "Ship the site"],
      ["C2", "site", "C2 · building"],
      ["C3", "house", "C3"],
      ["C4", "lamp", "C4 · waits for you"],
      ["C5", "lamp", "C5 · waits for you"],
      ["C6", "board", "C6 · note"],
      ["C7", "hut", "C7 · open"]
    ])
    const group = wire("Ship the site").id
    assert.deepEqual(view.things.map((t) => t.yards), [[group], [group], [group], [], [], [], []])
    assert.deepEqual(view.things.map((t) => t.tone), ["sign", "open", "built", "waits", "waits", "open", "open"])
    // What a label stands for, said in words for a person who cannot see
    // the picture: never by its colour or its drawing alone.
    assert.equal(thingOf(view, "C2").said, `C2, task: Write the pages. Being built: Ada since ${at("09:07")}. In Ship the site.`)
    assert.equal(thingOf(view, "C3").said, `C3, task: Pick the theme. Built ${at("09:30")}. In Ship the site.`)
    assert.equal(thingOf(view, "C4").said, "C4, question: Where should it run?. Waits for you.")
    assert.equal(thingOf(view, "C1").said, "C1, group: Ship the site. Open, fenced with the 2 cards inside it.")
  })

  test("counts every card the stream sent by its own state, open groups and waiting questions among the open, and the builders at work", () => {
    const view = village(pictured(), NOW)
    assert.deepEqual([view.built, view.builtToday, view.open, view.waits, view.atWork], [1, 1, 6, 2, 1])
    assert.equal(view.sub, "1 built · 6 open · 1 builder at work")
    assert.equal(view.unsent, "")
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
    assert.deepEqual(keyed(view), [["C20", "hall", "C20 · 3 inside"], ["C24", "board", "C24 · note"]])
    const built = thingOf(view, "C20")
    assert.deepEqual(built.inside.map((c) => [c.key, c.stands, c.closedToday]), [["C21", "done", false], ["C22", "done", true], ["C23", "dropped", true]])
    assert.match(built.said, /, 3 inside: C21 /)
    assert.equal(thingOf(view, "C24").card.within, "Move its files")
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
    assert.deepEqual(keyed(view), [["C30", "rubble", "C30 · dropped"], ["C31", "lamp", "C31 · answered"]])
    assert.equal(thingOf(view, "C31").lit, true)
    assert.equal(thingOf(view, "C31").said, "C31, question: Keep the comments?. Answered: Yes, for now.")
    assert.deepEqual([view.built, view.open], [0, 1])
  })

  test("a card whose inside loops back stands in the thread, drawn once", () => {
    const own = {...OWN, revision: 300}
    const a = card("la", 301, {card_key: "C40", title: "One", inside: "lb"})
    const b = card("lb", 302, {card_key: "C41", title: "Two", inside: "la"})
    const view = village(pictured([own, a, b]), NOW)
    assert.deepEqual(view.things.map((t) => t.card.key), ["C40", "C41"])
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
    assert.equal(dailyView.title, "2026-12-05")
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
      ["Ada", "at_work", wire("Write the pages").id, "C2 Write the pages"],
      ["Mira", "asked", wire("Old addresses keep working").id, "C6 Old addresses keep working"],
      ["Lin", "free", null, ""]
    ])
    assert.equal(view.atWork, 2)
    assert.deepEqual(view.crew.map((m) => m.said), [
      `Kai, at work on Read the filings since ${at("09:40")}.`,
      `Ada, at work on C2 Write the pages since ${at("09:07")}.`,
      "Mira, asked for C6 Old addresses keep working, not started.",
      `Lin, free since ${at("09:14")}.`
    ])
    assert.equal(view.aqua, wire("Pick the theme").id)

    const scene = layout(view, 1280)
    const site = scene.things.find((p) => p.thing.card.key === "C2")
    assert.deepEqual(site.crew.map(({member}) => member.name), ["Ada"])
    assert.ok(site.crew[0].at.x + site.crew[0].at.width <= site.at.x, "Ada stands before the site")
    assert.deepEqual(scene.things.find((p) => p.thing.card.key === "C6").crew.map(({member}) => member.name), ["Mira"])
    assert.deepEqual(scene.camps.flatMap((c) => c.crew.map(({member}) => member.name)), ["Kai", "Lin"])
    const house = scene.things.find((p) => p.thing.card.key === "C3")
    assert.deepEqual(house.aqua, {row: house.at.row, x: house.at.x + house.at.width, width: house.aqua.width})
    assert.equal(scene.camps.some((c) => c.aqua), false)
    // By the fire, which stands for no card, a member's label says they are
    // at work; at a thing, and free, it is their name.
    const label = (name, camp) => memberLabel(view.crew.find((m) => m.name === name), camp)
    assert.deepEqual([label("Kai", true), label("Lin", true), label("Mira", false)], ["Kai · at work", "Lin", "Mira"])
  })

  test("a member no longer on the crew is drawn nowhere, by the fire nor at work, though what it built stands (S61)", () => {
    const own = {...OWN, revision: 300, at_work: ["Ada", "Sol"]}
    const items = [...workspace.picture.filter((it) => it.kind !== "thread"), own]
    const all = village(pictured(items), NOW)
    assert.deepEqual(all.crew.map((m) => m.name).sort(), ["Ada", "Lin", "Sol"])
    // Lin and Sol deleted: the crew the status names now is Ada alone.
    const view = village(status(pictured(items), {kind: "changed", crew: ["Ada"]}), NOW)
    assert.deepEqual(view.crew.map((m) => m.name), ["Ada"])
    assert.deepEqual(keyed(view), keyed(all))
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
      for (const p of scene.things) assert.ok(p.at.width * scene.scale >= Math.min(labelWidth(p.thing.label), (scene.width - 2 * MARGIN - 4 * p.thing.yards.length) * scene.scale), `${width}: ${p.thing.label}`)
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
    const question = thingOf(view, "C4").card
    const site = thingOf(view, "C2").card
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
    assert.equal(await dismissCard(cyfr, thingOf(view, "C3").card), null)
    assert.deepEqual(calls.card, [
      [{card: question.id, act: "answer", question: wire("Where should it run?").question, picked: [1], words: "soon"}],
      [{card: site.id, act: "dismiss"}],
      [{card: site.id, act: "change", set: {title: "Write the four pages"}, base: wire("Write the pages").revision}],
      [{card: site.id, act: "dismiss"}],
      [{card: question.id, act: "answer", question: wire("Where should it run?").question, picked: [0]}]
    ])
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
    assert.deepEqual(keyed(view), keyed(village(pictured(), NOW)))
    assert.equal(village(bound(EMPTY, SHARED), NOW).title, SHARED.title)
  })

  test("an empty board there says to ask Aqua for a card, as no card is added by hand and no Aqua writes one unasked", () => {
    assert.match(page(), /\{empty && <p className="note">\{emptyWords\(state\.thread\)\}<\/p>\}/)
    assert.doesNotMatch(page(), /Aqua writes them here as you talk/)
    assert.equal(model.emptyWords(bound(EMPTY, SHARED).thread), "No cards yet. Ask your Aqua to add one.")
    // A thread of the person's own keeps its words.
    assert.equal(model.emptyWords({kind: "workspace", id: "t", title: "T"}), "No cards yet. Aqua writes them here as you talk.")
    assert.equal(model.emptyWords({kind: "daily", id: "daily", title: ""}), "No cards yet. Aqua writes them here as you talk.")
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
  test("is the village at 1.3.0, reading the thread's cards and how the CYFR stands, with an answer, a dismissal and a change of a card's words its only acts", () => {
    const m = manifest()
    assert.equal(m.name, "village")
    assert.equal(m.version, "1.3.0")
    assert.equal(m.type, undefined)
    const block = m.tincture
    assert.deepEqual(Object.keys(block).sort(), ["build", "canvas", "entry", "icon", "tagline"])
    assert.deepEqual(Object.keys(block.canvas).sort(), ["acts", "data"])
    assert.deepEqual(block.canvas.data, [CARDS, SYSTEM])
    assert.deepEqual(block.canvas.acts, ["answer.words", "dismiss", "change.words"])
  })

  test("declares no feed, preference or params, and the page asks the SDK for nothing but its stream, its card acts and a card's links", () => {
    const block = manifest().tincture
    for (const key of ["feeds", "prefs", "chrome", "widgets", "params"]) {
      assert.equal(block[key], undefined, key)
      assert.equal(block.canvas[key], undefined, key)
    }
    const sdkType = read("src/model.ts").match(/export interface Sdk \{([\s\S]*?)\n\}/)[1]
    assert.deepEqual([...sdkType.matchAll(/^ {2}(?:readonly )?(\w+)[(:]/gm)].map((m) => m[1]), ["on", "stream", "thread", "card", "links", "openLink", "ready"])
    assert.match(read("src/cyfr.d.ts"), /declare const cyfr: import\("\.\/model"\)\.Sdk;/)
    // The page calls the SDK at its start and in a press's handler; while it
    // draws, it reads a card's text's links alone.
    const calls = [...page().matchAll(/(\w+)\(cyfr\b/g)].map((m) => m[1])
    assert.deepEqual([...new Set(calls)].sort(), ["answerCard", "dismissCard", "openLink", "saveEdit", "start"])
    assert.deepEqual([...new Set([...page().matchAll(/\bcyfr\.(\w+)\(/g)].map((m) => m[1]))], ["links"])
    assert.doesNotMatch(read("src/model.ts") + read("src/paint.ts") + page(), /\b(request|grant|press|settings)\(/)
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
    assert.equal(await dismissCard(cyfr, thingOf(village(pictured(), NOW), "C2").card), "No answer came, so it is not known whether your change was saved: check the card before trying again")
  })
})
