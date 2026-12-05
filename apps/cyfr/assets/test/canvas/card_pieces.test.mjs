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
const {EMPTY, KEY, KINDS, REMOVAL, RESET, cards, drawCard, fold} = pieces

// A stand-in for the page's document: elements that keep their class,
// attributes, children and click listeners, and a click that runs them
// unless the element is disabled.
const doc = {
  createElement: (tag) => ({
    tag,
    attributes: {},
    children: [],
    listeners: [],
    disabled: false,
    append(...children) {
      this.children.push(...children)
    },
    setAttribute(name, value) {
      this.attributes[name] = String(value)
    },
    addEventListener(type, listener) {
      assert.equal(type, "click")
      this.listeners.push(listener)
    },
    click() {
      if (!this.disabled) for (const listener of this.listeners) listener()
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
    assert.equal(REMOVAL, vector.envelope.removal)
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

    // A question that asks one: its choices pressable while it waits.
    const one = drawCard(asking("one"), null, doc)
    assert.equal(textOf(ofClass(one, "card-mark")[0]), "Needs you")
    assert.deepEqual(
      ofClass(one, "card-choice").map(textOf),
      asking("one").choices
    )
    assert.ok(ofClass(one, "card-choice").every((choice) => !choice.disabled))

    // One that asks many carries no press value: its choices are shown and
    // none is pressable, since several are picked in the chat.
    const many = drawCard(asking("many"), null, doc)
    assert.equal(textOf(ofClass(many, "card-mark")[0]), "Needs you")
    assert.deepEqual(
      ofClass(many, "card-choice").map(textOf),
      asking("many").choices
    )
    assert.ok(ofClass(many, "card-choice").every((choice) => choice.disabled))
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

  test("fold each binding's changes in turn: an answer, a displaced file, a dismissal, a new title; the summaries and a reset", () => {
    for (const [name, binding] of Object.entries(BINDINGS)) {
      let held = pictures[name]
      for (const {items, cards: drawn} of binding.changes) {
        // A write's items come in the order it sends them, revisions rising.
        const revisions = items.map((item) => item.revision)
        assert.deepEqual(
          revisions,
          [...revisions].sort((a, b) => a - b),
          `${name} ${revisions}`
        )
        held = foldAll(items, held)
        assert.deepEqual(
          cards(held).map((card) => card[KEY]),
          drawn,
          `${name} ${items.map((item) => item.kind)}`
        )
        for (const item of items) {
          if (item.kind === REMOVAL || item.kind === RESET) assert.ok(!held.items.has(item[KEY]), item[KEY])
          else assert.equal(held.items.get(item[KEY]), item)
        }
      }
    }
    // The daily binding ends on its reset, which clears the picture.
    const [reset] = daily.changes.at(-1).items
    assert.equal(reset.kind, RESET)
    assert.equal(reset[KEY], daily.subject)
    assert.deepEqual([...foldAll(daily.changes.flatMap(({items}) => items), pictures.daily).items.keys()], [])

    // The answer: the question no longer waits, its pick shown, no press.
    const [answer, window, dismissal] = workspace.changes.map(({items}) => items)
    const afterAnswer = foldAll(answer, picture)
    const [answered] = answer
    const question = drawCard(cardOf(afterAnswer, answered[KEY]), null, doc)
    assert.equal(ofClass(question, "card-mark")[0].attributes.class, "card-mark card-mark-open")
    assert.deepEqual(
      ofClass(question, "picked").map(textOf),
      answered.answer.picked
    )
    assert.ok(ofClass(question, "card-choice").every((choice) => choice.disabled))

    // The 21st file: the newest drawn, the oldest of the twenty taken away,
    // and the card says one more.
    const [newest, displaced, counted] = window
    assert.deepEqual([newest.kind, displaced.kind, counted.kind], ["file", REMOVAL, "card"])
    const task = cardOf(foldAll(window, afterAnswer), counted[KEY])
    assert.deepEqual(
      task.files.map((file) => file[KEY]),
      [
        ...byKind("task")
          .files.map((file) => file[KEY])
          .filter((id) => id !== displaced[KEY]),
        newest[KEY]
      ]
    )
    assert.equal(task.files.length, 20)
    assert.equal(textOf(ofClass(drawCard(task, null, doc), "card-more")[0]), "and 1 more")

    // The dismissal takes its card away.
    assert.equal(cardOf(foldAll(dismissal, picture), dismissal[0][KEY]), undefined)

    // One history: each write that moves the workspace thread's summary
    // sends it on both bindings under one revision, the bound thread's own
    // item with its window counts, the daily binding's summary without them.
    const COUNTS = ["open_more", "closed_more", "jobs_more", "threads_more"]
    const summaries = (binding) =>
      binding.changes.flatMap(({items}) => items).filter((item) => item.kind === "thread" && item[KEY] === workspace.subject)
    const own = summaries(workspace)
    assert.ok(own.length > 0)
    assert.deepEqual(
      summaries(daily),
      own.map((item) => Object.fromEntries(Object.entries(item).filter(([field]) => !COUNTS.includes(field))))
    )
    for (const item of own) assert.deepEqual(COUNTS.filter((field) => field in item), COUNTS)
    // The new title reaches both pictures.
    const [retitled] = workspace.changes.at(-1).items
    const daylong = foldAll(daily.changes.slice(0, -1).flatMap(({items}) => items), pictures.daily)
    assert.equal(daylong.items.get(workspace.subject).title, retitled.title)
  })

  test("send a choice and Dismiss through cyfr.card, each a list of one, and send no change", async () => {
    const sdk = await canvasSdk()
    try {
      const question = asking("one")
      const element = drawCard(question, sdk.api, doc)
      ofClass(element, "card-choice")[1].click()
      ofClass(element, "card-dismiss")[0].click()
      await eventually(() => sdk.heard.filter(({verb}) => verb === "card").length === 2)

      const sent = sdk.heard.filter(({verb}) => verb === "card").map(({args}) => args)
      assert.deepEqual(
        sent.map(({acts}) => acts),
        [[{card: question[KEY], act: "answer", press: question.press[1]}], [{card: question[KEY], act: "dismiss"}]]
      )
      for (const {call} of sent) sdk.answer(call)

      // A question answered offers no press, and one that asks many none
      // at all; Dismiss still sends.
      const [answered] = workspace.changes[0].items
      for (const choice of ofClass(drawCard(asking("many"), sdk.api, doc), "card-choice")) choice.click()
      const after = drawCard(cardOf(fold(picture, answered), answered[KEY]), sdk.api, doc)
      for (const choice of ofClass(after, "card-choice")) choice.click()
      ofClass(after, "card-dismiss")[0].click()
      await eventually(() => sdk.heard.filter(({verb}) => verb === "card").length === 3)
      const last = sdk.heard.filter(({verb}) => verb === "card").at(-1).args
      assert.deepEqual(last.acts, [{card: answered[KEY], act: "dismiss"}])
      sdk.answer(last.call)

      assert.ok(sdk.heard.filter(({verb}) => verb === "card").every(({args}) => args.acts.every(({act}) => act !== "change")))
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
