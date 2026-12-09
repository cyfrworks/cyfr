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

import {
  BLANK,
  CARDS,
  COLUMNS,
  DONE_REFUSED,
  EMPTY,
  FIRST,
  STAYS,
  answerCard,
  board,
  bound,
  columnOf,
  dismissCard,
  dropped,
  editAct,
  finishedCount,
  fold,
  moveAct,
  moveCard,
  movable,
  openEdit,
  paramsKey,
  resynced,
  snapshotted,
  start
} from "../../../../../seed/entries/local/t/kanban/1.0.0/src/model.ts"

const VERSION = new URL("../../../../../seed/entries/local/t/kanban/1.0.0/", import.meta.url)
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
  const calls = {ready: 0, card: [], show: []}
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
    show(file) {
      calls.show.push(file)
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
    assert.equal(card(view, "Ship the site").key, "C1")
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
      set: {params: {streak: 4, days: [true, false, true], goal: 1.5, column: "doing"}}
    })
    assert.deepEqual(moveAct(card(view, "Ship the site"), "next"), {
      card: wire("Ship the site").id,
      act: "change",
      set: {params: {column: "next", color: null}}
    })
    assert.deepEqual(moveAct(card(view, "Old addresses keep working"), "next"), {
      card: wire("Old addresses keep working").id,
      act: "change",
      set: {params: {column: "next"}}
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
    assert.match(line, /if \(count === 0\) return <p className="none">Nothing done yet\.<\/p>;/)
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
      set: {title: "Old links keep working"}
    })
    assert.equal(editAct(edit, {title: note.title, text: note.text}), null)
  })
})

describe("the manifest", () => {
  test("is the kanban at 1.0.0, reading the cards alone, with the four acts and the columns as its params", () => {
    const m = manifest()
    assert.equal(m.name, "kanban")
    assert.equal(m.version, "1.0.0")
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

  test("declares no control, feed or preference, and the page asks the SDK for nothing but the cards, their acts and a file", () => {
    const block = manifest().tincture
    for (const key of ["controls", "feeds", "prefs", "chrome", "widgets"]) {
      assert.equal(block[key], undefined, key)
      assert.equal(block.canvas[key], undefined, key)
    }
    const sdkType = read("src/model.ts").match(/export interface Sdk \{([\s\S]*?)\n\}/)[1]
    assert.deepEqual([...sdkType.matchAll(/^ {2}(?:readonly )?(\w+)[(:]/gm)].map((m) => m[1]), ["on", "stream", "thread", "card", "show", "ready"])
    assert.match(read("src/cyfr.d.ts"), /declare const cyfr: import\("\.\/model"\)\.Sdk;/)
    // The page calls the SDK at its start and in a press's handler, never
    // while it draws.
    const calls = [...page().matchAll(/(\w+)\(cyfr\b/g)].map((m) => m[1])
    assert.deepEqual([...new Set(calls)].sort(), ["answerCard", "dismissCard", "moveCard", "saveEdit", "showFile", "start"])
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

  test("lay the columns out in tracks that never grow past the page", () => {
    const css = read("src/index.css")
    assert.match(css, /grid-template-columns: repeat\(4, minmax\(0, 1fr\)\) minmax\(0, 1\.75fr\);/)
    // A column stands as tall as its row, so a card dragged across below a
    // shorter column's last card is over that column (the proof's
    // kanban_move drags one there).
    assert.match(css, /\.board \{[^}]*align-items: stretch;/)
    assert.match(css, /@media \(max-width: 1099px\) \{[^@]*grid-template-columns: repeat\(2, minmax\(0, 1fr\)\);/)
    assert.match(css, /@media \(max-width: 639px\) \{[^@]*grid-template-columns: minmax\(0, 1fr\);/)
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
