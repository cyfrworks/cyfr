// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The card pieces a new canvas holds (Compendium.Scaffold's @card_pieces,
// written as `cards.js`), run as a canvas runs them: their text read out
// of the module that holds it, with Prima.Card's kinds put in as that
// module puts them in when it compiles; folded over the stream's vector
// (tests/fixtures/cards_stream.json) and drawn into a stand-in document,
// their presses sent through the SDK's own client.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {describe, test} from "node:test"

import {createClient} from "../../js/sdk/client.js"
import {CREDENTIAL, HANDSHAKE, toFrameMessage} from "../../js/sdk/wire.js"
import {eventually, fixture, stubSockets} from "../sdk/support.mjs"

const SCAFFOLD = new URL("../../../lib/compendium/scaffold.ex", import.meta.url)
const CARD = new URL("../../../../prima/lib/prima/card.ex", import.meta.url)
const vector = JSON.parse(readFileSync(new URL("../../../../../tests/fixtures/cards_stream.json", import.meta.url), "utf8"))

// Prima.Card's @kinds, as its source spells them.
function cardKinds() {
  const kinds = readFileSync(CARD, "utf8").match(/^ {2}@kinds ~w\(([^)]*)\)$/m)
  assert.ok(kinds, "Prima.Card names no @kinds")
  return kinds[1].split(/\s+/)
}

// The module's text as Compendium.Scaffold compiles it: the heredoc, its
// indentation taken off, the kinds' placeholder replaced by the kinds.
function piecesSource() {
  const source = readFileSync(SCAFFOLD, "utf8")
  const placeholder = source.match(/^ {2}@card_pieces_kinds "([^"]+)"$/m)
  const heredoc = source.match(/^ {2}@card_pieces_source ~S"""\n([\s\S]*?)^ {2}"""$/m)
  assert.ok(placeholder && heredoc, "Compendium.Scaffold holds no @card_pieces_source")
  const text = heredoc[1].replace(/^ {2}/gm, "")
  assert.ok(text.includes(placeholder[1]), "the card pieces name no kinds")
  return text.replace(placeholder[1], JSON.stringify(cardKinds()))
}

const pieces = await import(`data:text/javascript;base64,${Buffer.from(piecesSource()).toString("base64")}`)
const {EMPTY, KEY, KINDS, RESET, cards, drawCard, fold} = pieces

// A stand-in for the page's document: elements that keep their class,
// attributes, children and click and input listeners, a click that runs
// the click ones unless the element is disabled, and an input that runs
// the input ones.
const doc = {
  createElement: (tag) => ({
    tag,
    attributes: {},
    children: [],
    listeners: {click: [], input: []},
    disabled: false,
    append(...children) {
      this.children.push(...children)
    },
    setAttribute(name, value) {
      this.attributes[name] = String(value)
    },
    addEventListener(type, listener) {
      assert.ok(type in this.listeners, type)
      this.listeners[type].push(listener)
    },
    click() {
      if (!this.disabled) for (const listener of this.listeners.click) listener()
    },
    input(value) {
      this.value = value
      for (const listener of this.listeners.input) listener()
    }
  }),
  createTextNode: (text) => ({text})
}

// An element tree as markup, its texts escaped: what a person would see.
const escape = (text) => text.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll('"', "&quot;")
function html(node) {
  if (!node.tag) return escape(node.text)
  const attributes = Object.entries(node.attributes).map(([name, value]) => ` ${name}="${escape(value)}"`)
  return `<${node.tag}${attributes.join("")}${node.disabled ? " disabled" : ""}>${node.children.map(html).join("")}</${node.tag}>`
}

const all = (node, pick) => (node.tag ? [...(pick(node) ? [node] : []), ...node.children.flatMap((child) => all(child, pick))] : [])
const ofClass = (node, name) => all(node, (element) => (element.attributes.class ?? "").split(" ").includes(name))
const textOf = (node) => (node.tag ? node.children.map(textOf).join("") : node.text)

const foldAll = (items, picture = EMPTY) => items.reduce(fold, picture)
// The vector's two bindings, a workspace thread's and the daily one, each
// with its picture folded.
const {workspace, daily} = vector.bindings
const BINDINGS = {workspace, daily}
const pictures = {workspace: foldAll(workspace.picture), daily: foldAll(daily.picture)}
const picture = pictures.workspace
const cardOf = (picture, id) => cards(picture).find((card) => card[KEY] === id)
const byKind = (kind, held = picture) => cards(held).find((card) => card.card_kind === kind)
const asking = (asks) => cards(picture).find((card) => card.asks === asks)
const allCards = Object.values(pictures).flatMap((held) => cards(held))

// A canvas's SDK, shown live, and every message it posts the shell.
async function canvasSdk() {
  const [{frame, reply}] = fixture.canvas.handshake.valid
  const win = {location: {pathname: "/"}, parent: {}}
  const {api, onWindowMessage} = createClient({win, socketFn: stubSockets({opens: false}).socketFn, base: "https://cyfr.test/"})
  const channel = new MessageChannel()
  const heard = []
  channel.port1.onmessage = (event) => heard.push(event.data)
  onWindowMessage({source: win.parent, data: {v: 1, type: HANDSHAKE, frame}, ports: [channel.port2]})
  channel.port1.postMessage(toFrameMessage("canvas", frame, reply.canvas))
  channel.port1.postMessage({v: 1, type: CREDENTIAL, frame, credential: reply.credential})
  channel.port1.postMessage(toFrameMessage("state", frame, {state: "live"}))
  // Every send is answered, so no call waits out its half minute.
  const answer = (call) => channel.port1.postMessage(toFrameMessage("card", frame, {call, outcome: "accepted"}))
  await eventually(() => api.frame === frame)
  return {api, heard, answer, close: () => channel.port1.close()}
}

describe("the card pieces", () => {
  test("draw Prima.Card's kinds by their look, and read the stream by its envelope", () => {
    assert.deepEqual(KINDS, cardKinds())
    assert.equal(vector.stream, "cards.changes")
    assert.equal(KEY, vector.envelope.key)
    assert.deepEqual(vector.envelope.reread, [RESET])
  })

  test("fold each binding's picture into its cards, in order, each with the jobs and files that name it", () => {
    for (const [name, binding] of Object.entries(BINDINGS)) {
      const drawn = cards(pictures[name])
      assert.deepEqual(
        drawn.map((card) => card[KEY]),
        binding.cards,
        name
      )
      const jobs = binding.picture.filter((item) => item.kind === "job")
      const files = binding.picture.filter((item) => item.kind === "file")
      for (const card of drawn) {
        assert.deepEqual(
          card.jobs,
          jobs.filter((job) => job.card === card[KEY])
        )
        assert.deepEqual(
          card.files,
          files.filter((file) => file.card === card[KEY])
        )
      }
      // A job that names no card, and a thread's summary, are no card.
      assert.equal(drawn.flatMap((card) => card.jobs).length, jobs.filter((job) => job.card !== null).length, name)
      assert.ok(drawn.every((card) => card.kind === "card"), name)
    }
    // The positive controls: a task carries a job and a full window of
    // twenty files, a job names no card, and the daily picture holds a full
    // window of open cards beside a workspace thread's summary.
    const task = byKind("task")
    assert.equal(task.jobs.length, 1)
    assert.equal(task.files.length, 20)
    assert.ok(workspace.picture.some((item) => item.kind === "job" && item.card === null))
    assert.equal(cards(pictures.daily).filter((card) => card.stands === "open").length, 200)
    assert.ok(daily.picture.some((item) => item.kind === "thread" && item[KEY] === workspace.subject))
    assert.equal(daily.picture.find((item) => item[KEY] === daily.subject).open_more, 30)
  })

  test("draw each card by its fields: a kind they know by its look, any other plain", () => {
    for (const card of allCards) {
      const element = drawCard(card, null, doc)
      const known = KINDS.includes(card.card_kind)
      assert.equal(element.attributes.class, known ? `card card-${card.card_kind}` : "card", card.card_kind)
      assert.equal(element.attributes["data-card"], card[KEY])
      assert.equal(textOf(ofClass(element, "card-title")[0]), card.title)
    }
    // The positive control: the vector holds a kind no piece knows.
    assert.ok(allCards.some((card) => !KINDS.includes(card.card_kind)))

    for (const held of Object.values(pictures)) {
      const counted = byKind("group", held)
      const group = drawCard(counted, null, doc)
      assert.equal(textOf(ofClass(group, "card-count")[0]), `${counted.done} of ${counted.of} tasks done`)
    }

    const task = drawCard(byKind("task"), null, doc)
    assert.deepEqual(
      ofClass(task, "card-job").map(textOf),
      byKind("task").jobs.map((job) => job.member + job.status)
    )
    assert.deepEqual(
      ofClass(task, "card-file").map(textOf),
      byKind("task").files.map((file) => file.name)
    )
    assert.equal(textOf(ofClass(task, "card-text")[0]), byKind("task").text)

    // A question that asks one, and one that asks many: their choices
    // pressable while they wait, with a words box and Send beside them.
    for (const asks of ["one", "many"]) {
      const drawn = drawCard(asking(asks), null, doc)
      assert.equal(textOf(ofClass(drawn, "card-mark")[0]), "Needs you")
      assert.deepEqual(ofClass(drawn, "card-choice").map(textOf), asking(asks).choices)
      assert.ok(ofClass(drawn, "card-choice").every((choice) => !choice.disabled), asks)
      assert.equal(ofClass(drawn, "card-words").length, 1, asks)
      assert.equal(ofClass(drawn, "card-send").length, 1, asks)
    }
  })

  test("read no params: each card draws the same whatever its params hold", () => {
    const params = Object.values(BINDINGS)
      .flatMap((binding) => binding.picture)
      .filter((item) => item.kind === "card")
      .map((card) => card.params)
    // The positive controls: an object, a list and a number with a fraction.
    assert.ok(params.some((value) => value !== null && typeof value === "object" && !Array.isArray(value)))
    assert.ok(params.some(Array.isArray))
    assert.ok(params.some((value) => typeof value === "number" && !Number.isInteger(value)))

    for (const card of allCards) {
      const drawn = html(drawCard(card, null, doc))
      for (const other of [null, {column: "done"}, [1, 2], 2.5]) {
        assert.equal(html(drawCard({...card, params: other}, null, doc)), drawn, card.card_kind)
      }
    }
  })

  test("fold a reset into each binding's picture, which clears it for the fresh one", () => {
    for (const [name, binding] of Object.entries(BINDINGS)) {
      const reset = {[KEY]: binding.subject, kind: RESET, revision: 1, at: "2026-12-05T10:00:00Z"}
      assert.ok(pictures[name].items.size > 0, name)
      assert.deepEqual([...fold(pictures[name], reset).items.keys()], [], name)
      assert.deepEqual(cards(foldAll(binding.picture, fold(pictures[name], reset))).map((card) => card[KEY]), binding.cards, name)
    }
  })

  test("draw a question answered with its mark, its pick shown and no form, and a card's files past its window as how many more", () => {
    const question = asking("one")
    const answered = {...question, waits: false, answer: {picked: [question.choices[1]], words: null, at: "2026-12-05T10:00:00Z"}}
    const drawn = drawCard(answered, null, doc)
    assert.equal(ofClass(drawn, "card-mark")[0].attributes.class, "card-mark card-mark-open")
    assert.deepEqual(ofClass(drawn, "picked").map(textOf), answered.answer.picked)
    assert.ok(ofClass(drawn, "card-choice").every((choice) => choice.disabled))
    assert.deepEqual([...ofClass(drawn, "card-words"), ...ofClass(drawn, "card-send")], [])

    const task = byKind("task")
    assert.ok(task.files.length > 0)
    assert.equal(textOf(ofClass(drawCard({...task, files_more: 1}, null, doc), "card-more")[0]), "and 1 more")
  })

  test("send what the form holds and Dismiss through cyfr.card, each a list of one, and send no change", async () => {
    const sdk = await canvasSdk()
    try {
      const card = sent => sdk.heard.filter(({verb}) => verb === "card").slice(sent).map(({args}) => args)

      // A card that asks one: a second pick takes the first one's place.
      const one = asking("one")
      const oneDrawn = drawCard(one, sdk.api, doc)
      ofClass(oneDrawn, "card-choice")[0].click()
      ofClass(oneDrawn, "card-choice")[1].click()
      ofClass(oneDrawn, "card-send")[0].click()
      // A card that asks many: two picks and words, sent as one answer.
      const many = asking("many")
      const manyDrawn = drawCard(many, sdk.api, doc)
      ofClass(manyDrawn, "card-choice")[0].click()
      ofClass(manyDrawn, "card-choice")[2].click()
      ofClass(manyDrawn, "card-words")[0].value = "  and the drafts  "
      ofClass(manyDrawn, "card-send")[0].click()
      ofClass(oneDrawn, "card-dismiss")[0].click()
      await eventually(() => card(0).length === 3)

      assert.deepEqual(
        card(0).map(({acts}) => acts),
        [
          [{card: one[KEY], act: "answer", question: one.question, picked: [1]}],
          [{card: many[KEY], act: "answer", question: many.question, picked: [0, 2], words: "and the drafts"}],
          [{card: one[KEY], act: "dismiss"}]
        ]
      )
      for (const {call} of card(0)) sdk.answer(call)

      // A Send that holds nothing sends nothing and says so; a pick let go
      // is no pick.
      const empty = drawCard(many, sdk.api, doc)
      ofClass(empty, "card-choice")[1].click()
      ofClass(empty, "card-choice")[1].click()
      ofClass(empty, "card-words")[0].value = "   "
      ofClass(empty, "card-send")[0].click()
      assert.equal(ofClass(empty, "card-said")[0].textContent, "Pick a choice or write an answer first.")

      // Words run to 4,096 code points, counted as CYFR counts them: the
      // box cuts 4,097 emoji (8,194 UTF-16 units) to 4,096, which Send
      // sends whole; words past the bound that reach Send unbounded send
      // nothing and say why.
      const emoji = drawCard(many, sdk.api, doc)
      const box = ofClass(emoji, "card-words")[0]
      box.input("😀".repeat(4097))
      assert.equal(box.value, "😀".repeat(4096))
      ofClass(emoji, "card-send")[0].click()
      await eventually(() => card(0).length === 4)
      assert.deepEqual(card(3)[0].acts, [{card: many[KEY], act: "answer", question: many.question, words: "😀".repeat(4096)}])
      sdk.answer(card(3)[0].call)

      const long = drawCard(many, sdk.api, doc)
      ofClass(long, "card-words")[0].value = "e\u0301".repeat(2049)
      ofClass(long, "card-send")[0].click()
      assert.equal(ofClass(long, "card-said")[0].textContent, "This answer is too long: at most 4,096 characters.")

      // A question answered offers no form; Dismiss still sends.
      const answered = {...one, waits: false, answer: {picked: [one.choices[1]], words: null, at: "2026-12-05T10:00:00Z"}}
      const after = drawCard(cardOf(fold(picture, answered), answered[KEY]), sdk.api, doc)
      for (const choice of ofClass(after, "card-choice")) choice.click()
      ofClass(after, "card-dismiss")[0].click()
      await eventually(() => card(0).length === 5)
      assert.deepEqual(card(4)[0].acts, [{card: answered[KEY], act: "dismiss"}])
      sdk.answer(card(4)[0].call)

      assert.ok(card(0).every(({acts}) => acts.every(({act}) => act !== "change")))
    } finally {
      sdk.close()
    }
  })

  test("open a file through cyfr.show, by the file item's id", async () => {
    const sdk = await canvasSdk()
    try {
      const task = byKind("task")
      const element = drawCard(task, sdk.api, doc)
      for (const file of ofClass(element, "card-file")) file.click()
      await eventually(() => sdk.heard.filter(({verb}) => verb === "show").length === task.files.length)
      assert.deepEqual(
        sdk.heard.filter(({verb}) => verb === "show").map(({args}) => args),
        task.files.map((file) => ({file: file[KEY]}))
      )
    } finally {
      sdk.close()
    }
  })
})
