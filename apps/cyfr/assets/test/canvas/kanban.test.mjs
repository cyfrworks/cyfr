// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The shipped kanban (seed/entries/local/t/kanban): its model, everything
// the page does apart from drawing, run here as the page runs it (Node
// strips its types), against a stand-in for window.cyfr; and what its
// sources hold. The canvas proof drags its cards in a browser
// (tests/canvas-proof, kanban_move).

import assert from "node:assert/strict"
import {readFileSync, readdirSync} from "node:fs"
import {describe, test} from "node:test"

import {endsClear} from "./foot.mjs"
import {fixture} from "../sdk/support.mjs"

import {
  BLANK,
  CARDS,
  COLUMNS,
  DONE_REFUSED,
  EMPTY,
  FIRST,
  LINK_GONE,
  LINK_NOT_OPENED,
  STALE,
  STAYS,
  answerCard,
  askAqua,
  asksAqua,
  board,
  bound,
  chooseCard,
  columnOf,
  heading,
  dismissCard,
  dropped,
  editAct,
  finishedCount,
  fold,
  moveAct,
  moveCard,
  movable,
  openEdit,
  openLink,
  paramsKey,
  prose,
  resynced,
  saveEdit,
  snapshotted,
  start
} from "../../../../../seed/entries/local/t/kanban/1.4.1/src/model.ts"
import * as model from "../../../../../seed/entries/local/t/kanban/1.4.1/src/model.ts"

const VERSION = new URL("../../../../../seed/entries/local/t/kanban/1.4.1/", import.meta.url)
const SCAFFOLD = new URL("../../../lib/compendium/scaffold.ex", import.meta.url)

const read = (path) => readFileSync(new URL(path, VERSION), "utf8")
const manifest = () => JSON.parse(read("cyfr-manifest.json"))
const page = () => read("src/Kanban.tsx")
// One component of the page's source: from its `function` to the next top-level one.
const component = (name) => {
  const source = page()
  const from = source.search(new RegExp(`\\n(export default )?function ${name}\\(`))
  assert.ok(from >= 0, name)
  const to = source.indexOf("\nfunction ", from + 1)
  return source.slice(from, to < 0 ? undefined : to)
}

const settle = () => new Promise((resolve) => setImmediate(resolve))

// window.cyfr as the kanban uses it: each stream open kept, opened or
// refused by the test; each card act kept, answered with the next of
// `answers`.
function sdk() {
  const opens = []
  const calls = {ready: 0, card: [], show: [], openLink: [], settings: []}
  const answers = []
  const cyfr = {
    thread: {kind: "workspace", id: THREAD, title: "Move the blog"},
    on: () => () => {},
    settings(page, ref = null) {
      calls.settings.push([page, ref])
    },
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
    show(file) {
      calls.show.push(file)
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

// The stream's vector (tests/fixtures/cards_stream.json), which the
// shipped canvas's test reads too: its workspace thread's binding, whose
// picture holds a group in Doing, a card inside it whose params are a
// list, a finished one whose params are a number, two waiting questions,
// a note with no params and a habit whose params are an object.
const vector = JSON.parse(readFileSync(new URL("../../../../../tests/fixtures/cards_stream.json", import.meta.url), "utf8"))
const {workspace} = vector.bindings
const THREAD = workspace.subject
const wire = (title) => workspace.picture.find((it) => it.kind === "card" && it.title === title)

// What the vector does not carry, told after its picture at later
// revisions: the thread's own item counting cards not sent, a card in To
// check, one whose column the kanban does not know, and a finished group
// holding a dropped card.
const told = (id, revision, fields) => ({
  ...wire("Old addresses keep working"), id, revision, card_key: "", text: "", card_kind: "task", order: revision, ...fields
})
const LATER = [
  {...workspace.picture.find((it) => it.kind === "thread"), revision: 300, open_more: 1, closed_more: 2},
  told("kb_check", 301, {title: "Check the old links", params: {column: "to_check"}}),
  told("kb_sideways", 302, {title: "Sideways", params: {column: "done"}}),
  told("kb_retire", 303, {title: "Retire the old host", card_kind: "group", mark: "done", stands: "done", params: {column: "doing"}}),
  told("kb_off", 304, {title: "Turn the old host off", mark: "dropped", stands: "dropped", inside: "kb_retire"})
]
const PICTURE = [...workspace.picture, ...LATER]

// The picture heard whole, as after an open: each item at its own
// revision, then its snapshot.
const pictured = (items = PICTURE) =>
  snapshotted(items.reduce((held, it) => fold(held, it, it.revision), resynced(bound(EMPTY, {kind: "workspace", id: THREAD, title: "Move the blog"}))))
const titles = (cards) => cards.map((card) => card.title)
const column = (view, id) => view.columns.find((c) => c.id === id)
const card = (view, title) =>
  [...view.columns.flatMap((c) => c.cards), ...view.done, ...view.done.flatMap((c) => c.inside)].find((c) => c.title === title)

describe("the stream", () => {
  test("is read by the vector's envelope: an item named by its id, a reset never kept", () => {
    assert.equal(vector.stream, CARDS)
    assert.equal(vector.envelope.key, "id")
    assert.deepEqual(vector.envelope.reread, ["reset"])
    const state = pictured()
    assert.equal(fold(state, {id: THREAD, kind: "reset", revision: 900, at: "2026-12-05T10:00:00Z"}, 900), state)
  })

  test("is the thread's cards alone, opened once, and ready() follows its open, a refused one among them", async () => {
    const opened = sdk()
    const states = []
    const stop = start(opened.cyfr, (state) => states.push(state))
    assert.deepEqual(opened.opens.map((o) => [o.name, o.subject]), [[CARDS, null]])
    assert.equal(opened.calls.ready, 0)
    opened.opens[0].accept()
    await settle()
    assert.equal(opened.calls.ready, 1)
    for (const it of PICTURE) opened.opens[0].send(CARDS, it)
    opened.opens[0].send("snapshot")
    assert.equal(states.at(-1).told, true)
    assert.equal(states.at(-1).cards.size, new Set(PICTURE.map((it) => it.id)).size)
    assert.equal(board(states.at(-1)).title, "Move the blog")
    stop()

    const refused = sdk()
    const later = []
    start(refused.cyfr, (state) => later.push(state))
    refused.opens[0].refuse(new Error("This canvas may not read the thread's cards."))
    await settle()
    assert.equal(refused.calls.ready, 1)
    assert.equal(later.at(-1).refusal, "This canvas may not read the thread's cards.")
    assert.equal(refused.opens.length, 1)
  })
})

describe("the columns", () => {
  test("are New, Next, Doing and To check, in order, and Done is none of them", () => {
    assert.deepEqual(COLUMNS.map((c) => [c.id, c.label]), [["new", "New"], ["next", "Next"], ["doing", "Doing"], ["to_check", "To check"]])
    assert.equal(FIRST, "new")
    assert.equal(columnOf({column: "done"}), "new")
  })

  test("each open card stands in its params' column: none, an unknown one or params of another shape stand in New, a waiting card first", () => {
    const view = board(pictured())
    assert.deepEqual(view.columns.map((c) => c.id), ["new", "next", "doing", "to_check"])
    assert.deepEqual(titles(column(view, "new").cards), [
      "Where should it run?",
      "What comes over from the old blog?",
      "Write the pages",
      "Old addresses keep working",
      "Walk at noon",
      "Sideways"
    ])
    assert.deepEqual(titles(column(view, "next").cards), [])
    assert.deepEqual(titles(column(view, "doing").cards), ["Ship the site"])
    assert.deepEqual(titles(column(view, "to_check").cards), ["Check the old links"])
    // A card inside another stands in its own column and names the one
    // that holds it.
    assert.equal(card(view, "Write the pages").within, "Ship the site")
    // A card is named by its title: its key is read nowhere and drawn nowhere.
    assert.equal(wire("Ship the site").card_key, "C1")
    assert.equal("key" in card(view, "Ship the site"), false)
    assert.doesNotMatch(page(), /card\.key|card_key/)
    assert.equal(card(view, "Ship the site").count, "1 of 2 tasks done")
    assert.equal(card(view, "Ship the site").dismiss, "Dismiss with all inside")
    // A habit is a kind the kanban draws plain.
    assert.equal(card(view, "Walk at noon").kind, "")
    assert.equal(view.openCount, 8 + 1)
    assert.equal(view.openMore, 1)
  })

  test("a card can be moved while its params are none or an object; params of another shape, written for another reader, are not replaced by a move", () => {
    for (const params of [undefined, null, {}, {streak: 4}]) assert.equal(movable(params), true, JSON.stringify(params))
    for (const params of [["doing", 2], 0.75, "doing", true]) assert.equal(movable(params), false, JSON.stringify(params))
    const view = board(pictured())
    assert.equal(card(view, "Write the pages").movable, false)
    assert.equal(card(view, "Write the pages").column, "new")
    assert.equal(moveAct(card(view, "Write the pages"), "next"), null)
    assert.equal(card(view, "Walk at noon").movable, true)
    // Such a card says why in Move's place.
    assert.equal(STAYS, "Can't be moved here: it was made for another canvas")
    assert.match(component("CardItem"), /<footer className="acts">\s*\{!card\.movable && <span className="muted">\{STAYS\}<\/span>\}\s*\{card\.movable && \(/)
  })
})

describe("a move", () => {
  test("is a change of the card's params alone: the params it read, with only the column changed", () => {
    const view = board(pictured())
    assert.deepEqual(moveAct(card(view, "Walk at noon"), "doing"), {
      card: wire("Walk at noon").id,
      act: "change",
      set: {params: {streak: 4, days: [true, false, true], goal: 1.5, column: "doing"}},
      base: wire("Walk at noon").revision
    })
    assert.deepEqual(moveAct(card(view, "Ship the site"), "next"), {
      card: wire("Ship the site").id,
      act: "change",
      set: {params: {column: "next", color: null}},
      base: wire("Ship the site").revision
    })
    assert.deepEqual(moveAct(card(view, "Old addresses keep working"), "next"), {
      card: wire("Old addresses keep working").id,
      act: "change",
      set: {params: {column: "next"}},
      base: wire("Old addresses keep working").revision
    })
    // To the column it stands in, nothing is sent.
    assert.equal(moveAct(card(view, "Ship the site"), "doing"), null)
  })

  test("a drop over another column moves the card, over Done it moves nothing and says why, and over its own column or no column nothing happens", () => {
    const view = board(pictured())
    const walk = card(view, "Walk at noon")
    assert.deepEqual(dropped(walk, "next"), {column: "next"})
    assert.deepEqual(dropped(walk, "done"), {said: DONE_REFUSED})
    assert.equal(DONE_REFUSED, "Only Aqua moves a card to Done")
    assert.equal(dropped(walk, "new"), null)
    assert.equal(dropped(walk, null), null)
    // The page moves on a column's drop alone and says Done's words.
    assert.match(
      component("Kanban"),
      /const outcome = dropped\(card, under\(e\.clientX, e\.clientY\)\);\s*if \(outcome && "column" in outcome\) move\(card, outcome\.column\);\s*else if \(outcome\) say\(card\.id, outcome\.said\);/
    )
  })

  test("sends one act and says nothing once it stands; a refused one is said in the refusal's words", async () => {
    const {cyfr, calls, answers} = sdk()
    const walk = card(board(pictured()), "Walk at noon")
    assert.equal(await moveCard(cyfr, walk, "to_check"), null)
    assert.deepEqual(calls.card, [[moveAct(walk, "to_check")]])
    answers.push({outcome: "refused", reason: "conflict", at: 0})
    assert.equal(await moveCard(cyfr, walk, "next"), "This card has changed")
    answers.push({outcome: "refused", reason: "rate_limited", at: 0})
    assert.equal(await moveCard(cyfr, walk, "next"), "Too many at once: try again in a minute")
    answers.push({outcome: "cancelled"})
    assert.equal(await moveCard(cyfr, walk, "next"), "Nothing was sent")
    // To its own column it sends nothing.
    assert.equal(await moveCard(cyfr, walk, "new"), null)
    assert.equal(calls.card.length, 4)
  })

  test("a card moved stands where it was moved until its params read otherwise: the stream's move, or another change of Aqua's", () => {
    const state = pictured()
    const walk = card(board(state), "Walk at noon")
    const moving = new Map([[walk.id, {column: "doing", from: paramsKey(walk.params)}]])
    assert.equal(card(board(state, moving), "Walk at noon").column, "doing")
    // The stream shows the move.
    const shown = fold(state, {...wire("Walk at noon"), params: {...walk.params, column: "doing"}, revision: 400}, 400)
    assert.equal(card(board(shown, moving), "Walk at noon").column, "doing")
    // Aqua changed the params before the move stood, dropping the column:
    // the card stands where its params now keep it.
    const changed = fold(state, {...wire("Walk at noon"), params: {streak: 5}, revision: 400}, 400)
    assert.equal(card(board(changed, moving), "Walk at noon").column, "new")
    // The page lets a move go once the card's params read otherwise than it
    // was moved from, and at once when its send is refused.
    const kanban = component("Kanban")
    assert.match(kanban, /return !card \|\| paramsKey\(card\.params\) !== move\.from;/)
    assert.match(kanban, /moveCard\(cyfr, card, column\)\.then\(\(text\) => \{\s*if \(text === null\) return;\s*setMoving/)
  })

  test("is reached by the keyboard and a finger as by the pointer: Move opens a row of the other columns, focused on its first", () => {
    const item = component("CardItem")
    assert.match(item, /\{card\.movable && \(\s*<button\s+ref=\{moveButton\}\s+type="button"\s+className="chip move"\s+aria-expanded=\{choosing\}/)
    assert.match(item, /onClick=\{\(\) => setChoosing\(!choosing\)\}/)
    assert.match(item, /role="group"\s+aria-label="Move to"/)
    assert.match(item, /COLUMNS\.filter\(\(\{ id \}\) => id !== card\.column\)\.map\(\(\{ id, label \}, index\) => \(\s*<button key=\{id\} ref=\{index === 0 \? firstChoice : undefined\} type="button" className="chip action" onClick=\{\(\) => choose\(id\)\}>/)
    assert.match(item, /if \(choosing\) firstChoice\.current\?\.focus\(\);/)
    // Escape closes the row and gives the focus back to Move.
    assert.match(item, /if \(event\.key !== "Escape"\) return;\s*setChoosing\(false\);\s*moveButton\.current\?\.focus\(\);/)
    // A finger drags from Move alone, which the page does not scroll from;
    // anywhere else a finger scrolls the page.
    assert.match(component("Kanban"), /if \(!onMove && \(event\.pointerType === "touch" \|\| target\.closest\("button, input, textarea, a"\)\)\) return;/)
    assert.match(read("src/index.css"), /\.chip\.move \{[^}]*touch-action: none;/)
  })
})

describe("Done", () => {
  test("holds the cards Aqua marked done or dropped, a finished card's own drawn inside it, and its line counts those not sent", () => {
    const view = board(pictured())
    assert.deepEqual(titles(view.done), ["Pick the theme", "Retire the old host"])
    assert.equal(card(view, "Pick the theme").within, "Ship the site")
    assert.deepEqual(titles(card(view, "Retire the old host").inside), ["Turn the old host off"])
    assert.deepEqual(view.done.map((c) => c.mark), ["Done", "Done"])
    assert.equal(card(view, "Turn the old host off").mark, "Dropped")
    assert.equal(finishedCount(view.done), 3)
    assert.equal(view.finished, 3 + 2)
    assert.equal(view.closedMore, 2)
    // A params column on a finished card moves it out of Done no more than
    // a drop does.
    assert.ok(view.columns.every((c) => c.cards.every((open) => !open.closed)))
  })

  test("no card is dragged out of it: a finished card cannot be moved and is drawn with no act", () => {
    const view = board(pictured())
    for (const done of [...view.done, ...view.done.flatMap((c) => c.inside)]) {
      assert.equal(done.movable, false, done.title)
      assert.equal(moveAct(done, "next"), null)
    }
    assert.match(component("Kanban"), /const press = \(card: CardView, event: ReactPointerEvent<HTMLElement>\) => \{\s*if \(!card\.movable \|\| event\.button !== 0\) return;/)
    assert.doesNotMatch(component("ClosedItem"), /<button|onClick|onPointerDown/)
    assert.doesNotMatch(component("Finished"), /onPointerDown/)
  })

  test("folds into one line, Finished · n, which Show opens, as the shipped canvas folds finished cards", () => {
    const line = component("Finished")
    // With none finished, Done's heading and its 0 say so.
    assert.match(line, /if \(count === 0\) return null;/)
    assert.match(line, /<b className="tabular">Finished · \{count\}<\/b>/)
    assert.match(line, /\{cards\.map\(\(card\) => card\.title\)\.join\(", "\)\}/)
    assert.match(line, /onClick=\{\(\) => setShown\(!shown\)\}>\s*\{shown \? "Hide" : "Show"\}/)
    assert.match(line, /\{more > 0 && \(shown \|\| cards\.length === 0\) && <p className="more">\{more\} more finished<\/p>\}/)
    assert.match(component("Kanban"), /<Finished cards=\{view\.done\} count=\{view\.finished\} more=\{view\.closedMore\} \/>/)
  })
})

describe("an open card's acts", () => {
  test("answer, dismiss and edit as the shipped canvas's do, each a list of one", async () => {
    const {cyfr, calls, answers} = sdk()
    const view = board(pictured())
    const question = card(view, "Where should it run?")
    const note = card(view, "Old addresses keep working")
    assert.equal(await answerCard(cyfr, question, {picked: [1], words: " soon "}), null)
    assert.equal(await answerCard(cyfr, question, BLANK), "Pick a choice or write an answer first")
    assert.equal(await dismissCard(cyfr, note), null)
    answers.push({outcome: "refused", reason: "not_found", at: 0})
    assert.equal(await dismissCard(cyfr, note), "This card is gone")
    assert.deepEqual(calls.card, [
      [{card: question.id, act: "answer", question: wire("Where should it run?").question, picked: [1], words: "soon"}],
      [{card: note.id, act: "dismiss"}],
      [{card: note.id, act: "dismiss"}]
    ])
    const edit = openEdit(note)
    assert.deepEqual(editAct(edit, {title: "Old links keep working", text: note.text}), {
      card: note.id,
      act: "change",
      set: {title: "Old links keep working"},
      base: wire("Old addresses keep working").revision
    })
    assert.equal(editAct(edit, {title: note.title, text: note.text}), null)
  })
})

// The shared thread of the wire's vector, as the SDK's tests read it: a
// canvas's open on a chat of several people.
const SHARED = fixture.shared.handshake.valid[0].reply.canvas.thread

describe("a shared thread", () => {
  test("is drawn as a workspace thread is: its title, and the open and finished cards its summary counts", () => {
    assert.equal(SHARED.kind, "shared")
    assert.deepEqual(bound(EMPTY, SHARED).thread, {kind: "shared", id: SHARED.id, title: SHARED.title})
    // Its picture: the vector's cards under the chat's own item.
    const items = workspace.picture.map((it) => (it.kind === "thread" ? {...it, id: SHARED.id, title: SHARED.title, at_work: []} : it))
    const state = snapshotted(items.reduce((held, it) => fold(held, it, it.revision), resynced(bound(EMPTY, SHARED))))
    const shared = board(state)
    const own = board(pictured(workspace.picture))
    assert.equal(shared.title, SHARED.title)
    assert.deepEqual([shared.openCount, shared.finished], [own.openCount, own.finished])
    assert.deepEqual(shared.columns, own.columns)
    // Before the picture, the handshake's title stands.
    assert.equal(board(bound(EMPTY, SHARED)).title, SHARED.title)
    assert.match(component("Kanban"), /<h1>\{view\.title\}<\/h1>\s*\{state\.told && !empty && \(\s*<p className="tabular">\s*\{view\.openCount\} open · \{view\.finished\} finished/)
  })

  test("an empty board there says to ask Aqua for a card, as no card is added by hand and no Aqua writes one unasked, and offers no press", () => {
    assert.equal(model.emptyWords(bound(EMPTY, SHARED).thread), "No cards yet. Ask your Aqua to add one.")
    assert.equal(asksAqua(bound(EMPTY, SHARED).thread), false)
  })
})

describe("a board with no card", () => {
  const own = [{kind: "workspace", id: "t", title: "T"}, {kind: "daily", id: "daily", title: ""}]

  test("says one line and offers Ask Aqua, which opens Aqua's panel, in place of its columns", () => {
    for (const thread of own) {
      assert.equal(model.emptyWords(thread), "Nothing here yet. Ask Aqua for something and its cards show here.")
      assert.equal(asksAqua(thread), true)
    }
    const {cyfr, calls} = sdk()
    askAqua(cyfr)
    assert.deepEqual(calls.settings, [["aqua", null]])
    // The page draws the line and the press where the board would stand: no
    // empty column, no count of nothing beside the heading.
    const kanban = component("Kanban")
    assert.match(kanban, /\{empty \? \(\s*<div className="empty">\s*<p>\{emptyWords\(state\.thread\)\}<\/p>\s*\{asksAqua\(state\.thread\) && \(\s*<button type="button" className="chip action" onClick=\{\(\) => askAqua\(cyfr\)\}>\s*Ask Aqua\s*<\/button>\s*\)\}\s*<\/div>\s*\) : \(\s*<div className="board">/)
    assert.match(kanban, /\{state\.told && !empty && \(/)
  })

  test("an empty column says nothing but its heading and count", () => {
    assert.doesNotMatch(page(), /Nothing (new|next|under way|to check|done yet)/)
    assert.doesNotMatch(page(), /no column yet|marked by Aqua/)
  })
})

describe("the heading", () => {
  const day = (y, m, d) => new Date(Date.UTC(y, m - 1, d)).toLocaleDateString(undefined, {weekday: "long", month: "long", day: "numeric", timeZone: "UTC"})
  const daily = (title) => bound(EMPTY, {kind: "daily", id: "daily", title})

  test("of the daily thread is its day as a person writes it, never the date's digits", () => {
    const now = new Date("2026-12-18T12:00:00Z")
    assert.equal(heading(daily("2026-12-05"), now), day(2026, 12, 5))
    assert.doesNotMatch(heading(daily("2026-12-05"), now), /\d{4}-\d{2}/)
    // The stream's own item names the day too.
    const told = fold(resynced(daily("")), {id: "daily", kind: "thread", title: "2026-12-05", revision: 1}, 1)
    assert.equal(board(told, new Map(), now).title, day(2026, 12, 5))
    // A daily thread that names no day is headed by today's, in the person's zone.
    assert.equal(heading(model.canvas(daily(""), {appearance: {time_zone: "Pacific/Kiritimati"}}), now), day(2026, 12, 19))
    assert.equal(heading(model.canvas(daily("Today"), {appearance: {time_zone: "UTC"}}), now), day(2026, 12, 18))
  })

  test("of a workspace or a shared thread is its title, a date's digits among them", () => {
    assert.equal(heading(bound(EMPTY, {kind: "workspace", id: "t", title: "2026-12-05"}), new Date()), "2026-12-05")
    assert.equal(board(pictured()).title, "Move the blog")
  })
})

describe("a question", () => {
  const view = () => board(pictured())

  test("that asks one is answered by a press on a choice, at once, with the words the form holds", async () => {
    const {cyfr, calls} = sdk()
    const one = card(view(), "Where should it run?")
    assert.equal(one.asks, "one")
    assert.equal(await chooseCard(cyfr, one, {picked: [], words: " it keeps the addresses "}, 1), null)
    assert.equal(await chooseCard(cyfr, one, BLANK, 2), null)
    assert.deepEqual(calls.card, [
      [{card: one.id, act: "answer", question: one.question, picked: [1], words: "it keeps the addresses"}],
      [{card: one.id, act: "answer", question: one.question, picked: [2]}]
    ])
    const form = component("AnswerForm")
    assert.match(form, /onClick=\{\(\) => \(one \? send\(\(\) => chooseCard\(cyfr, card, draft, index\)\) : setDraft\(pick\(draft, index\)\)\)\}/)
    // Send, on such a card, is for words alone.
    assert.match(form, /\{!one \|\| draft\.words\.trim\(\) !== "" \? \(\s*<button/)
  })

  test("an answer on its way is the one shown: no other choice is picked and no other word written until it comes back, and a refused one leaves the draft", () => {
    const sent = {picked: [0], words: "the short ones"}
    assert.equal(model.redraft(sent, {picked: [0, 1], words: "the short ones"}, true), sent)
    assert.equal(model.redraft(sent, {...sent, words: "all of them"}, true), sent)
    const next = {picked: [0, 1], words: "the short ones"}
    assert.equal(model.redraft(sent, next, false), next)
    const form = component("AnswerForm")
    assert.match(form, /const setDraft = \(next: Draft\) => setShown\(\(held\) => keepDraft\(card, redraft\(held, next, sending\)\)\);/)
    assert.match(form, /readOnly=\{sending\}/)
    // Every change of the draft goes through it.
    assert.doesNotMatch(form.replace(/const setDraft = .*\n/, ""), /setShown\(/)
  })

  test("that asks many has its choices picked and let go, and Send answers", () => {
    assert.deepEqual(model.pick(model.pick(BLANK, 2), 0), {picked: [0, 2], words: ""})
    assert.deepEqual(model.pick({picked: [0, 2], words: "x"}, 0), {picked: [2], words: "x"})
    assert.match(component("AnswerForm"), /aria-pressed=\{one \? undefined : draft\.picked\.includes\(index\)\}/)
  })

  test("says an answer is on its way and takes no second press until it is refused", () => {
    const form = component("AnswerForm")
    assert.match(form, /const send = \(answer: \(\) => Promise<string \| null>\) => \{\s*if \(sending\) return;\s*setSending\(true\);/)
    assert.match(form, /if \(said !== null\) setSending\(false\);/)
    assert.match(form, /aria-disabled=\{sending\}/)
    assert.doesNotMatch(form, /\sdisabled=/)
    // Send stays where it is while it sends, so the focus a press by the
    // keyboard left on it stays; only a choice's own send, with no Send
    // drawn, says so in a line beside it.
    assert.match(form, /<button type="button" className="chip action" aria-disabled=\{sending\} onClick=\{\(\) => send\(\(\) => answerCard\(cyfr, card, draft\)\)\}>\s*\{sending \? "Sending…" : "Send"\}\s*<\/button>\s*\) : \(\s*sending && <span className="muted">Sending…<\/span>/)
    assert.doesNotMatch(form, /\{sending \? \(\s*<span/)
  })

  test("answered and still open is marked Answered and shows what was answered; any other open card carries no mark", () => {
    const wired = wire("Where should it run?")
    const answered = card(board(pictured([...PICTURE, {...wired, waits: false, answer: {picked: ["Fly"], words: "sooner"}, revision: 900}])), "Where should it run?")
    assert.equal(answered.mark, "Answered")
    assert.deepEqual(answered.choices.filter((c) => c.picked).map((c) => c.label), ["Fly"])
    assert.equal(answered.words, "sooner")
    assert.equal(card(view(), "Where should it run?").mark, "Needs you")
    for (const title of ["Ship the site", "Old addresses keep working", "Walk at noon"]) assert.equal(card(view(), title).mark, "", title)
    const drawn = component("Answer")
    assert.match(drawn, /<span key=\{index\} className=\{picked \? "chip picked" : "chip"\}>\s*\{picked && "✓ "\}\s*\{label\}/)
    assert.match(drawn, /\{card\.words && <q className="answer">\{card\.words\}<\/q>\}/)
    assert.match(component("CardItem"), /\{card\.question \? <AnswerForm key=\{card\.form\} card=\{card\} say=\{say\} \/> : <Answer card=\{card\} \/>\}/)
    assert.match(component("ClosedItem"), /<Answer card=\{card\} \/>/)
  })
})

describe("a card's kind", () => {
  test("is said where it tells something, a question, a note or a group, and never on a task", () => {
    assert.match(page(), /const KIND_WORDS: Record<string, string> = \{ question: "Question", note: "Note", group: "Group" \};/)
    assert.match(component("Meta"), /const kind = KIND_WORDS\[card\.kind\];\s*if \(!kind && !card\.within\) return null;/)
  })
})

describe("a change's base", () => {
  // A card read at revision 1, and the same card at revision 2, changed by
  // someone else before the person's save or drop.
  const first = told("kb_based", 1, {title: "Book the ferry", text: "Before Friday"})
  const later = {...first, text: "Before Thursday", revision: 2}
  const at = (items) => card(board(pictured([...workspace.picture, ...items])), "Book the ferry")

  test("an Edit begun on revision 1 saves with base 1 after revision 2 arrived; a stale answer keeps it open on the person's words, now on revision 2, to save again or cancel", async () => {
    const {cyfr, calls, answers} = sdk()
    const edit = openEdit(at([first]))
    assert.equal(edit.base, 1)
    assert.equal(at([first, later]).text, "Before Thursday")
    const values = {title: "Book the early ferry", text: "Before Friday"}
    answers.push({outcome: "refused", reason: "stale", at: 0, revision: 2})
    // Nothing to say where the person pressed: the Edit's own line says it.
    assert.equal(await saveEdit(cyfr, edit, values), undefined)
    assert.deepEqual(calls.card, [[{card: "kb_based", act: "change", set: {title: "Book the early ferry"}, base: 1}]])
    // Told, the person saves again over revision 2.
    assert.equal(edit.base, 2)
    assert.equal(model.editNote(edit, at([first, later])), model.UNSAVED)
    assert.equal(model.UNSAVED, "Not saved: this card changed while you were typing; it now reads as shown above. Save again to replace it with your words.")
    // What saving again replaces stands above the person's words.
    assert.deepEqual(model.standing(edit, at([first, later])), {title: "Book the ferry", text: "Before Thursday"})
    assert.equal(model.standing(edit, at([first])), null)
    assert.equal(await saveEdit(cyfr, edit, values), null)
    assert.deepEqual(calls.card[1], [{card: "kb_based", act: "change", set: {title: "Book the early ferry"}, base: 2}])
    // Only a Save that stands closes Edit.
    assert.match(component("CardItem"), /if \(reason === undefined\) return;\s*if \(reason === null\) close\(\);\s*say\(reason\);/)
  })

  test("a Save refused stale before the card as it now stands is drawn offers no second Save until it is, and says the card is on its way", async () => {
    const {cyfr, answers} = sdk()
    const edit = openEdit(at([first]))
    answers.push({outcome: "refused", reason: "stale", at: 0, revision: 2})
    assert.equal(await saveEdit(cyfr, edit, {title: "Book the early ferry", text: "Before Friday"}), undefined)
    // Revision 2 is not drawn yet: nothing stands above the words, and no Save.
    assert.equal(model.standing(edit, at([first])), null)
    assert.equal(model.saveable(edit, at([first])), false)
    assert.equal(model.editNote(edit, at([first])), model.COMING)
    assert.equal(model.COMING, "Not saved: this card changed while you were typing. The card as it now stands is on its way, and Save comes back once it is shown above.")
    // Drawn: it stands above the words, the line says a second Save replaces it, and Save is offered.
    assert.deepEqual(model.standing(edit, at([first, later])), {title: "Book the ferry", text: "Before Thursday"})
    assert.equal(model.editNote(edit, at([first, later])), model.UNSAVED)
    assert.equal(model.saveable(edit, at([first, later])), true)
    // The page offers Save only when saveable.
    const item = component("CardItem")
    assert.match(item, /\{saveable\(open\.edit, card\) && \(\s*<button type="button" className="chip action" onClick=\{\(\) => saveEdit\(cyfr, open\.edit, open\.values, redraw\)\.then\(saved\)\}>/)
    assert.doesNotMatch(item, /setSending|!sending/)
  })

  test("an Edit open while its card is moved on another screen keeps the person's words where the card is drawn now, and says the card changed", () => {
    const before = at([first])
    let edits = model.beginEdit(new Map(), before)
    const {edit} = edits.get("kb_based")
    assert.deepEqual(edits.get("kb_based").values, {title: "Book the ferry", text: "Before Friday"})
    edits = model.keepWords(edits, edit, {title: "Book the early ferry", text: "Before Friday"})
    // Someone moves it to Doing: revision 2, drawn in another column.
    const moved = card(board(pictured([...workspace.picture, first, {...first, revision: 2, params: {column: "doing"}}])), "Book the ferry")
    assert.equal([before.column, moved.column].join(), "new,doing")
    const found = edits.get(moved.id)
    assert.deepEqual(found.values, {title: "Book the early ferry", text: "Before Friday"})
    assert.equal(found.edit.base, 1)
    assert.equal(model.editNote(found.edit, moved), model.CHANGED)
    assert.equal(model.CHANGED, "This card changed while you were typing; it now reads as shown above. Your words stay here until you save or cancel.")
    assert.equal(model.editNote(found.edit, before), null)
    const item = component("CardItem")
    assert.match(item, /onChange=\{\(event\) => write\(\{ \.\.\.open\.values, title: event\.target\.value \}\)\}/)
    assert.match(item, /\{editNote\(open\.edit, card\) && <p className="reason">\{editNote\(open\.edit, card\)\}<\/p>\}/)
    // The card as it stands now is drawn above the person's words.
    assert.deepEqual(model.standing(found.edit, moved), {title: "Book the ferry", text: "Before Friday"})
    assert.match(item, /const now = open && standing\(open\.edit, card\);/)
    assert.match(item, /<div className="edit">\s*\{now && \(\s*<p className="muted">\s*Now on the card: <b>\{now\.title\}<\/b>\s*\{now\.text && ` · \$\{now\.text\}`\}\s*<\/p>\s*\)\}\s*<input aria-label="Title"/)
    // Cancel lets the words go.
    assert.equal(model.endEdit(edits, edit).get(moved.id), undefined)
  })

  test("a Save pending while its card is moved is the Edit drawn in the new column, offers no second Save, and once accepted closes it there", async () => {
    const {cyfr, calls} = sdk()
    let edits = model.beginEdit(new Map(), at([first]))
    const {edit} = edits.get("kb_based")
    edits = model.keepWords(edits, edit, {title: "Book the early ferry", text: "Before Friday"})
    let answer
    cyfr.card = (acts) => {
      calls.card.push(acts)
      return new Promise((resolve) => (answer = resolve))
    }
    const saving = saveEdit(cyfr, edit, edits.get("kb_based").values)
    // Moved meanwhile: drawn in Doing, its Edit there the one whose Save is on its way.
    const moved = card(board(pictured([...workspace.picture, first, {...first, revision: 2, params: {column: "doing"}}])), "Book the ferry")
    assert.equal(edits.get(moved.id).edit, edit)
    assert.equal(model.saveable(edit, moved), false)
    answer({outcome: "accepted"})
    assert.equal(await saving, null)
    assert.equal(calls.card.length, 1)
    // The accepted Save closes that Edit wherever its card is drawn by then;
    // a later Edit of the same card is not closed by it.
    assert.equal(model.endEdit(edits, edit).get(moved.id), undefined)
    const again = model.beginEdit(model.endEdit(edits, edit), moved)
    assert.equal(model.endEdit(again, edit), again)
    // The page holds the Edits above the cards; a CardItem drawn again in
    // another column keeps none of its own.
    assert.match(component("Kanban"), /const \[edits, setEdits\] = useState<Edits>\(\(\) => new Map\(\)\);/)
    assert.match(component("Kanban"), /open=\{edits\.get\(card\.id\) \?\? null\}\s*setEdits=\{setEdits\}/)
    const item = component("CardItem")
    assert.doesNotMatch(item, /useState<Edit/)
    assert.match(item, /const close = \(\) => open && setEdits\(\(edits\) => endEdit\(edits, open\.edit\)\);/)
  })

  test("an Edit whose card is finished, dismissed or deleted on another screen stays with the person's words to copy and says why, with no Save", () => {
    let edits = model.beginEdit(new Map(), at([first]))
    edits = model.keepWords(edits, edits.get("kb_based").edit, {title: "Book the early ferry", text: "Before Friday"})
    const openIds = (items) => board(pictured([...workspace.picture, ...items])).columns.flatMap((column) => column.cards.map((c) => c.id))
    // Still open: nothing is left.
    assert.deepEqual(model.leftEdits(edits, openIds([first])), [])
    // Finished: drawn in Done, no longer in a column.
    const [finished] = model.leftEdits(edits, openIds([first, {...first, revision: 2, stands: "done"}]))
    assert.deepEqual(finished.values, {title: "Book the early ferry", text: "Before Friday"})
    // Dismissed or deleted: gone from the picture.
    assert.equal(model.leftEdits(edits, openIds([])).length, 1)
    assert.equal(model.GONE, "This card was finished or removed, so your change can't be saved to it. Your words stay here to copy.")
    // The page draws each one with the words, GONE and Close, and no Save.
    const kanban = component("Kanban")
    assert.match(kanban, /const gone = leftEdits\(\s*edits,\s*view\.columns\.flatMap\(\(column\) => column\.cards\.map\(\(card\) => card\.id\)\),\s*\);/)
    assert.match(kanban, /\{gone\.map\(\(open\) => \(\s*<LeftEdit key=\{open\.edit\.card\} open=\{open\} close=\{\(\) => setEdits\(\(now\) => endEdit\(now, open\.edit\)\)\} \/>/)
    const drawn = component("LeftEdit")
    assert.match(drawn, /<input aria-label="Title" readOnly value=\{open\.values\.title\} \/>/)
    assert.match(drawn, /<textarea aria-label="Text" rows=\{3\} readOnly value=\{open\.values\.text\} \/>/)
    assert.match(drawn, /<p className="reason">\{GONE\}<\/p>/)
    assert.doesNotMatch(drawn, /Save/)
  })

  test("a drag begun on revision 1 moves with base 1, and a stale answer lets the move go so the card stands where revision 2 keeps it", async () => {
    const {cyfr, calls, answers} = sdk()
    const dragged = at([first])
    answers.push({outcome: "refused", reason: "stale", at: 0, revision: 2})
    assert.equal(await moveCard(cyfr, dragged, "doing"), STALE)
    assert.deepEqual(calls.card, [[{card: "kb_based", act: "change", set: {params: {column: "doing"}}, base: 1}]])
    assert.equal(moveAct(at([first, later]), "doing").base, 2)
    // The drag sends the card it was pressed on; a refused move is let go.
    assert.match(component("Kanban"), /const press = \(card: CardView, event: ReactPointerEvent<HTMLElement>\) => \{[\s\S]*if \(outcome && "column" in outcome\) move\(card, outcome\.column\);/)
    assert.match(component("Kanban"), /moveCard\(cyfr, card, column\)\.then\(\(text\) => \{\s*if \(text === null\) return;\s*setMoving/)
  })
})

describe("a card's links", () => {
  const TEXT = "Tickets at (https://ferry.example/book?day=fri), the plan at https://cyfr.example/visit/shr_trip? " +
    "Not javascript:alert(1), not www.ferry.example, not https://ada@ferry.example/ and not ferry.example/https://x"
  const note = card(board(pictured([...workspace.picture, told("kb_links", 7, {title: "Ferry", text: TEXT})])), "Ferry")

  test("draw each link the SDK found where it placed it, and the words around it as text", () => {
    // cyfr.links(TEXT) as the SDK answers it: each link with its place.
    const found = [{url: "https://ferry.example/book?day=fri", start: 12, end: 46}, {url: "https://cyfr.example/visit/shr_trip", start: 61, end: 96}]
    const pieces = prose(TEXT, found)
    assert.deepEqual(pieces.filter((piece) => "link" in piece).map((piece) => piece.link), found.map((link) => link.url))
    assert.equal(pieces.map((piece) => piece.link ?? piece.text).join(""), TEXT)
    assert.deepEqual(prose("No address here", []), [{text: "No address here"}])
    assert.deepEqual(prose("", []), [])
  })

  test("a link's press asks CYFR to open it with the card, the revision drawn and the address, and says what opened nothing", async () => {
    const {cyfr, calls, answers} = sdk()
    assert.equal(await openLink(cyfr, note, "https://ferry.example/book?day=fri"), null)
    answers.push({outcome: "refused", reason: "not_found"})
    assert.equal(model.linkWords(await openLink(cyfr, note, "https://cyfr.example/visit/shr_trip"), note), model.LINK_REFUSED)
    answers.push({outcome: "cancelled"})
    assert.equal(model.linkWords(await openLink(cyfr, note, "https://ferry.example/book?day=fri"), note), LINK_NOT_OPENED)
    assert.deepEqual(calls.openLink, [
      ["kb_links", 7, "https://ferry.example/book?day=fri"],
      ["kb_links", 7, "https://cyfr.example/visit/shr_trip"],
      ["kb_links", 7, "https://ferry.example/book?day=fri"]
    ])
    // The page draws an open card's text and a finished card's this way.
    const drawn = component("Prose")
    assert.match(drawn, /prose\(card\.text, cyfr\.links\(card\.text\)\)/)
    assert.match(drawn, /<button key=\{index\} type="button" className="link" onClick=\{\(\) => openLink\(cyfr, card, piece\.link\)\.then\(setMissed\)\}>/)
    assert.match(component("CardItem"), /\{card\.text && <Prose card=\{card\} \/>\}/)
    assert.match(component("ClosedItem"), /\{card\.text && <Prose card=\{card\} \/>\}/)
    assert.doesNotMatch(page(), /<p className="text">\{card\.text\}<\/p>/)
  })
  test("a link CYFR did not open says what is true: the card changed since it was drawn, or the link, still on it, is not one a card opens", async () => {
    const note = card(board(pictured([...workspace.picture, told("kb_links", 7, {title: "Ferry", text: TEXT})])), "Ferry")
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
    const note = card(board(pictured([...workspace.picture, told("kb_links", 7, {title: "Ferry", text: TEXT})])), "Ferry")
    const {cyfr, calls, answers} = sdk()
    // A title-only change made revision 8; the page still draws 7 when CYFR's refusal comes.
    answers.push({outcome: "refused", reason: "not_found"})
    const missed = await openLink(cyfr, note, "https://ferry.example/book?day=fri")
    assert.deepEqual(missed, {revision: 7, refused: true})
    assert.equal(model.linkWords(missed, note), model.LINK_REFUSED)
    // Revision 8 is drawn: the same press's line says the card changed.
    const renamed = card(board(pictured([...workspace.picture, told("kb_links", 8, {title: "The ferry", text: TEXT})])), "The ferry")
    assert.equal(model.linkWords(missed, renamed), LINK_GONE)
    assert.equal(calls.openLink.length, 1)
    // The page reads the line against the card it draws, not as the answer came.
    const drawn = component("Prose")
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

describe("the manifest", () => {
  test("is the kanban at 1.4.1, reading the cards alone, with the four acts and the columns as its params", () => {
    const m = manifest()
    assert.equal(m.name, "kanban")
    assert.equal(m.version, "1.4.1")
    assert.equal(m.type, undefined)
    const block = m.tincture
    assert.deepEqual(Object.keys(block).sort(), ["build", "canvas", "entry", "icon", "tagline"])
    assert.deepEqual(Object.keys(block.canvas).sort(), ["acts", "data", "params"])
    assert.deepEqual(block.canvas.data, [CARDS])
    assert.deepEqual(block.canvas.acts, ["answer.words", "dismiss", "change.words", "change.params"])
    const shape = block.canvas.params
    assert.deepEqual(Object.keys(shape.fields), ["column"])
    assert.deepEqual(shape.fields.column.values, COLUMNS.map((c) => c.id))
    assert.deepEqual(shape.fields.column.labels, Object.fromEntries(COLUMNS.map((c) => [c.id, c.label])))
  })

  test("declares no feed or preference, and the page asks the SDK for nothing but the cards, their acts, a file, a card's links and Aqua's panel", () => {
    const block = manifest().tincture
    for (const key of ["feeds", "prefs", "chrome", "widgets"]) {
      assert.equal(block[key], undefined, key)
      assert.equal(block.canvas[key], undefined, key)
    }
    const sdkType = read("src/model.ts").match(/export interface Sdk \{([\s\S]*?)\n\}/)[1]
    assert.deepEqual([...sdkType.matchAll(/^ {2}(?:readonly )?(\w+)[(:]/gm)].map((m) => m[1]), ["on", "stream", "thread", "card", "show", "links", "openLink", "settings", "ready"])
    assert.match(read("src/cyfr.d.ts"), /declare const cyfr: import\("\.\/model"\)\.Sdk;/)
    // The page calls the SDK at its start and in a press's handler; while it
    // draws, it reads a card's text's links alone.
    const calls = [...page().matchAll(/(\w+)\(cyfr\b/g)].map((m) => m[1])
    assert.deepEqual([...new Set(calls)].sort(), ["answerCard", "askAqua", "chooseCard", "dismissCard", "moveCard", "openLink", "saveEdit", "showFile", "start"])
    assert.deepEqual([...new Set([...page().matchAll(/\bcyfr\.(\w+)\(/g)].map((m) => m[1]))], ["links"])
  })
})

describe("the sources", () => {
  test("set no markup and reach no other origin", () => {
    const pages = files(new URL("src/", VERSION)).concat([new URL("index.html", VERSION)])
    assert.ok(pages.some((file) => file.pathname.endsWith("/Kanban.tsx")))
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

  test("lay the columns out in tracks that never grow past the page: five of one width, one row scrolled sideways on a narrow page, stacked on a phone", () => {
    const css = read("src/index.css")
    // Done is as wide as each column the person keeps.
    assert.match(css, /\.board \{[^}]*grid-template-columns: repeat\(5, minmax\(0, 1fr\)\);/)
    // A column stands as tall as its row, so a card dragged across below a
    // shorter column's last card is over that column (the proof's
    // kanban_move drags one there).
    assert.match(css, /\.board \{[^}]*align-items: stretch;/)
    // Beside Aqua's open panel the columns keep one row, never two by two:
    // five fit down to 1000px, and below that the board scrolls sideways.
    assert.match(css, /@media \(max-width: 999px\) \{\s*\.board \{\s*grid-template-columns: repeat\(5, minmax\(200px, 1fr\)\);\s*overflow-x: auto;/)
    assert.doesNotMatch(css, /repeat\(2,/)
    assert.match(css, /@media \(max-width: 760px\) \{[^@]*\.board \{\s*grid-template-columns: minmax\(0, 1fr\);\s*overflow-x: visible;/)
    // On a phone an empty column is its heading alone.
    assert.match(css, /@media \(max-width: 760px\) \{[^@]*\.board \.column \{\s*min-height: 0;/)
  })

  test("write by one scale, nothing under 12px, and a press tall enough for a finger on a phone", () => {
    const css = read("src/index.css")
    const sizes = [...css.matchAll(/font-size: (\d+)px/g)].map((m) => Number(m[1]))
    assert.deepEqual([...new Set(sizes)].sort((a, b) => a - b), [12, 13, 14, 22])
    assert.match(css, /\nhtml \{[^}]*--control: 32px;[^}]*font-size: 14px;/)
    assert.match(css, /@media \(max-width: 760px\) \{\s*html \{\s*--control: 40px;/)
    assert.match(css, /\.chip \{[^}]*min-height: var\(--control\);[^}]*font-size: 13px;/)
  })

  test("carry a light and a dark mode: every colour is a role with both values in the one :root block that opens the stylesheet, and none is written in place", () => {
    const css = read("src/index.css")
    assert.ok(css.startsWith(":root {"))
    const end = css.indexOf("\n}\n")
    const roles = css.slice(0, end)
    const rest = css.slice(end).replace(/\/\*[\s\S]*?\*\//g, "")
    assert.match(roles, /^ {2}color-scheme: light dark;$/m)
    const declared = [...roles.matchAll(/^ {2}(--[\w-]+): (.*);$/gm)]
    assert.ok(declared.length >= 17)
    for (const [, name, value] of declared) assert.match(value, /^light-dark\((#[0-9a-f]{6}|rgb\([^)]*\)), (#[0-9a-f]{6}|rgb\([^)]*\))\)$/, name)
    // Outside it: no hex, no colour function, no colour by name, and no second color-scheme.
    assert.doesNotMatch(rest, /#[0-9a-fA-F]{3,8}\b|\b(rgba?|hsla?|hwb|lab|lch|oklab|oklch|light-dark)\(|color-scheme/)
    assert.doesNotMatch(rest, /:\s*(white|black|red|green|blue|gray|grey|orange|yellow|purple)\b/)
    // Every role the rules use is declared.
    const names = new Set(declared.map(([, name]) => name))
    for (const [, used] of rest.matchAll(/var\((--[\w-]+)\)/g)) assert.ok(names.has(used) || used === "--control", used)
  })

  test("its dependencies are exactly the react template's, and its lockfile's root names the same", () => {
    const template = reactTemplatePackages()
    const pkg = JSON.parse(read("package.json"))
    assert.equal(pkg.name, "kanban")
    assert.deepEqual(pkg.dependencies, template.dependencies)
    assert.deepEqual(pkg.devDependencies, template.devDependencies)
    const lock = JSON.parse(read("package-lock.json"))
    assert.equal(lock.name, "kanban")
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
    assert.equal(await dismissCard(cyfr, card(board(pictured()), "Old addresses keep working")), "No answer came, so it is not known whether your change was saved: check the card before trying again")
  })
})

test("the page ends clear of the dock and Aqua's icon, which float over the screen's foot", () => {
  endsClear(read("src/index.css"), "main", 2)
})
