// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A canvas as one screen holds it: pages and a stream merged by one rule,
// readings that start over, a hand's edits and what becomes of them, and
// what a person types into a form before they send it.

import assert from "node:assert/strict";
import { test } from "node:test";

import { CanvasStore, type Notice, type Told, whyNot } from "../src/canvas/store.ts";
import type { FormField, NodeView } from "../src/canvas/types.ts";
import { FakeHome, THREAD, batch, later, page, settle, view } from "./canvas.ts";

const note = (node: string, text: string, changed = 1, more: Partial<NodeView> = {}) => view(node, { note: { text } }, { changed, rect: { x: 0, y: 0, w: 200, h: 200 }, ...more });
const textOf = (store: CanvasStore, node: string) => (store.view(node)?.is as { note?: { text: string } } | undefined)?.note?.text;

function opened(answers: Record<string, unknown>) {
  const home = new FakeHome(answers);
  const notices: Notice[] = [];
  const told: Told[] = [];
  const store = new CanvasStore(home, THREAD, (notice) => notices.push(notice));
  store.watch((change) => told.push(change));
  store.open();
  return { home, store, notices, told };
}

const FIELDS: FormField[] = [
  { key: "name", label: "Your name", is: "words", needed: true },
  { key: "size", label: "Size", is: "one", choices: [{ key: "s", label: "Small" }, { key: "l", label: "Large" }] },
  { key: "news", label: "Send me news", is: "yes_or_no" },
];
const form = (face: string, fields = FIELDS, more: Partial<NodeView> = {}) => view("signup", { form: { title: "Sign up", fields, send: "Send" } }, { face, ...more });

test("a canvas is read in pages, followed after the first page's revision, and every node is the one told at the highest revision", async () => {
  const second = later<unknown>();
  const { home, store } = opened({ "canvas.read": ({ after }: { after?: string }) => (after === undefined ? page(5, [note("a", "page a", 3), note("b", "page b", 5)], { next: "b" }) : second.promise) });
  await settle();
  assert.equal(store.standing, "reading");
  assert.deepEqual([home.reading.get("canvas.changes")?.cursor, home.asked("canvas.read")], ["5", [{ thread: THREAD }, { thread: THREAD, after: "b" }]]);

  // The stream runs ahead of the second page: what it tells is newer than what the page then brings.
  home.says("canvas.changes", batch(7, [note("c", "stream c", 7)]));
  home.says("canvas.changes", batch(8, [note("a", "stream a", 8)]));
  second.resolve(page(6, [note("c", "page c", 6), note("d", "page d", 2)]));
  await settle();
  assert.deepEqual([store.standing, store.revision, store.size], ["live", 8, 4]);
  assert.deepEqual(["a", "b", "c", "d"].map((node) => textOf(store, node)), ["stream a", "page b", "stream c", "page d"]);
  // An item is read after its revision: a view older than what is held changes nothing.
  home.says("canvas.changes", batch(9, [note("a", "late", 4)]));
  assert.deepEqual([textOf(store, "a"), store.revision], ["stream a", 9]);
});

test("a removal leaves its revision behind until the last page is in, so a page on its way cannot bring the node back", async () => {
  const second = later<unknown>();
  const { home, store } = opened({ "canvas.read": ({ after }: { after?: string }) => (after === undefined ? page(5, [note("a", "a", 3)], { next: "a" }) : second.promise) });
  await settle();
  home.says("canvas.changes", batch(6, [], [{ node: "b", at: 6 }, { node: "a", at: 6 }]));
  assert.equal(store.view("a"), undefined);
  second.resolve(page(5, [note("b", "was read before it was removed", 4), note("c", "c", 5)]));
  await settle();
  assert.deepEqual([store.view("b"), textOf(store, "c"), store.standing], [undefined, "c", "live"]);
  // The reading is whole: the revision is forgotten, and the name can be a node again.
  home.says("canvas.changes", batch(9, [note("b", "another b", 3, { made: 3 })]));
  assert.equal(textOf(store, "b"), "another b");
});

test("a reused name is another node: it is told as remade, and nothing typed for the first carries over", async () => {
  const { home, store, told } = opened({ "canvas.read": page(4, [form("face-1", FIELDS, { made: 2, changed: 4 })]) });
  await settle();
  store.fill("signup", "name", { words: "Ana" });
  home.says("canvas.changes", batch(6, [form("face-1", FIELDS, { made: 6, changed: 6 })], [{ node: "signup", at: 5 }]));
  assert.deepEqual([[...(told.at(-1) as Told).remade], store.draft("signup")], [["signup"], undefined]);
});

test("a reading starts over with nothing kept on reread, on a gap and on another activation, and an answer the earlier reading asked for is dropped", async () => {
  const slow = later<unknown>();
  let reads = 0;
  const { home, store, told } = opened({ "canvas.read": () => (++reads === 1 ? page(3, [note("a", "first", 3)], { next: "a" }) : reads === 2 ? slow.promise : page(9, [note("z", "anew", 9)])) });
  await settle();
  home.says("canvas.changes", { reread: true });
  assert.deepEqual([store.size, store.revision, store.standing, (told.at(-1) as Told).all], [0, 0, "reading", true]);
  await settle();
  // The page the first reading waited for comes now, and changes nothing.
  slow.resolve(page(3, [note("b", "from the reading that is over", 3)]));
  await settle();
  assert.deepEqual([store.size, textOf(store, "z"), store.view("b"), home.reading.get("canvas.changes")?.cursor], [1, "anew", undefined, "9"]);

  for (const reason of ["gap", "activation_changed"]) {
    const before = home.asked("canvas.read").length;
    home.ends("canvas.changes", reason);
    assert.equal(store.standing, "reading", reason);
    await settle();
    assert.deepEqual([home.asked("canvas.read").length, home.asked("canvas.read").at(-1), store.standing], [before + 1, { thread: THREAD }, "live"], reason);
  }
  // Any other end is the end: it says so, and reads nothing by itself.
  home.ends("canvas.changes", "revoked");
  assert.deepEqual([store.standing, store.trouble], ["over", "You are in this thread no more."]);
});

test("a page that brings no node and no end is a fault that is shown, and is not asked for again in a loop", async () => {
  const { home, store } = opened({ "canvas.read": page(3, [], { next: "a" }) });
  await settle();
  assert.deepEqual([store.standing, home.asked("canvas.read").length, home.reading.get("canvas.changes")], ["fault", 1, undefined]);
  assert.match(store.trouble ?? "", /nothing in it/);
});

test("a hand's edit shows at once, one batch flies at a time, and what is written meanwhile goes in the next", async () => {
  const first = later<unknown>();
  let applies = 0;
  const { home, store } = opened({ "canvas.read": page(4, [note("a", "a", 4), note("b", "b", 4)]), "canvas.apply": () => (++applies === 1 ? first.promise : { applied: { revision: 6, replaced: [], more: 0 } }) });
  await settle();
  store.hold("a", { x: 50, y: 60, w: 200, h: 200 });
  assert.deepEqual(store.view("a")?.rect, { x: 50, y: 60, w: 200, h: 200 });
  store.write([{ set: { node: "a", rect: { x: 50, y: 60, w: 200, h: 200 } } }]);
  store.write([{ set: { node: "b", rect: { x: 1, y: 1, w: 200, h: 200 } } }]);
  store.write([{ set: { node: "b", name: "B", rect: { x: 2, y: 2, w: 200, h: 200 } } }]);
  await settle();
  assert.deepEqual(home.asked("canvas.apply"), [{ thread: THREAD, base: 4, ops: [{ set: { node: "a", rect: { x: 50, y: 60, w: 200, h: 200 } } }] }]);
  first.resolve({ applied: { revision: 5, replaced: [], more: 0 } });
  await settle();
  assert.deepEqual(home.asked("canvas.apply")[1], { thread: THREAD, base: 4, ops: [{ set: { node: "b", name: "B", rect: { x: 2, y: 2, w: 200, h: 200 } } }] });
  // It stays where the hand put it until the stream brings the revision that wrote it.
  assert.deepEqual(store.view("a")?.rect, { x: 50, y: 60, w: 200, h: 200 });
  home.says("canvas.changes", batch(5, [note("a", "a", 5, { rect: { x: 50, y: 60, w: 200, h: 200 } })]));
  assert.deepEqual([store.view("a")?.rect, store.view("a")?.changed], [{ x: 50, y: 60, w: 200, h: 200 }, 5]);
});

test("an edit the home did not keep is withdrawn, said in the words of what was newer, and the nodes are read again", async () => {
  const newer = [
    { node: "a", what: "locked", revision: 7, by: { person: "per_ben", through: "hand" } },
    { node: "a", what: "kind", revision: 7, by: { person: "per_ben", through: "aqua" } },
  ];
  const { home, store, notices } = opened({
    "canvas.read": ({ of }: { of?: object }) => (of ? page(7, [note("a", "theirs", 7, { locked: true, rect: { x: 9, y: 9, w: 200, h: 200 } })]) : page(4, [note("a", "a", 4)])),
    "canvas.apply": { changed: { revision: 7, newer, more: 3 } },
  });
  await settle();
  store.hold("a", { x: 50, y: 60, w: 200, h: 200 });
  store.write([{ set: { node: "a", rect: { x: 50, y: 60, w: 200, h: 200 } } }]);
  await settle();
  assert.deepEqual(home.asked("canvas.read").at(-1), { thread: THREAD, of: { nodes: ["a"] } });
  assert.deepEqual([store.view("a")?.rect, store.view("a")?.locked, textOf(store, "a")], [{ x: 9, y: 9, w: 200, h: 200 }, true, "theirs"]);
  assert.deepEqual(notices.map(({ says, by }) => [says, by?.person]), [
    ["Your change was not kept: it was locked.", "per_ben"],
    ["Your change was not kept: it became something else.", "per_ben"],
    ["3 more of your changes were not kept.", undefined],
  ]);
  assert.deepEqual(["gone", "there", "place", "rows.r7"].map(whyNot), ["it was removed", "something of that name is there already", "it was moved somewhere else", "its rows r7 was changed meanwhile"]);
});

test("out of reach nothing is written: the edit is refused here and nothing is kept for later", async () => {
  const { home, store, notices } = opened({ "canvas.read": page(4, [note("a", "a", 4)]) });
  await settle();
  store.away = true;
  store.hold("a", { x: 5, y: 5, w: 200, h: 200 });
  store.write([{ set: { node: "a", rect: { x: 5, y: 5, w: 200, h: 200 } } }]);
  assert.equal(await store.act("a", undefined, { pressed: {} }), "changed");
  await settle();
  assert.deepEqual([home.asked("canvas.apply"), store.view("a")?.rect, notices.length], [[], { x: 0, y: 0, w: 200, h: 200 }, 1]);
});

test("a form is private until it is sent: typing calls nothing, and sending is one act with every field and the face that was on the screen", async () => {
  const { home, store } = opened({ "canvas.read": page(4, [form("face-1")]), "canvas.act": { acted: { revision: 5, told: true } } });
  await settle();
  const before = home.calls.length;
  store.fill("signup", "name", { words: "Ana" });
  store.fill("signup", "size", { picked: ["l"] });
  store.fill("signup", "news", { yes: false });
  assert.equal(home.calls.length, before);
  assert.equal(await store.send("signup", "face-1"), "acted");
  assert.deepEqual(home.asked("canvas.act"), [{ thread: THREAD, node: "signup", seen: "face-1", did: { sent: [{ key: "name", value: { words: "Ana" } }, { key: "size", value: { picked: ["l"] } }, { key: "news", value: { yes: false } }] } }]);
  assert.equal(store.draft("signup"), undefined);
  // What is needed and missing is said here, and nothing is sent.
  assert.equal(await store.send("signup", "face-1"), "refused");
  assert.deepEqual([store.draft("signup")?.trouble, home.asked("canvas.act").length], ["Still needed: Your name.", 1]);
});

test("a form that changes under a draft keeps what was typed, lays it against the new fields, and lists what has no field as not sent", async () => {
  const { home, store } = opened({ "canvas.read": page(4, [form("face-1")]), "canvas.act": { acted: { revision: 9, told: true } } });
  await settle();
  store.fill("signup", "name", { words: "Ana" });
  store.fill("signup", "size", { picked: ["l"] });
  store.fill("signup", "news", { yes: true });
  // The name stays, "Large" is no choice any more, and the last question is gone.
  const changed: FormField[] = [{ key: "name", label: "Full name", is: "words", needed: true }, { key: "size", label: "Size", is: "one", choices: [{ key: "s", label: "Small" }] }, { key: "age", label: "Age", is: "figure" }];
  home.says("canvas.changes", batch(6, [form("face-2", changed, { changed: 6 })]));
  const draft = store.draft("signup");
  assert.deepEqual([draft?.earlier, draft?.values, draft?.unsent], [true, { name: { words: "Ana" } }, [{ label: "Size", value: { picked: ["l"] } }, { label: "Send me news", value: { yes: true } }]]);
  // A press that was aimed at the form as it was sends nothing. A fresh one, on the form as it is, does.
  assert.equal(await store.send("signup", "face-1"), "changed");
  assert.equal(home.asked("canvas.act").length, 0);
  assert.equal(await store.send("signup", "face-2"), "acted");
  assert.deepEqual(home.asked("canvas.act")[0]?.did, { sent: [{ key: "name", value: { words: "Ana" } }] });
});

test("an act the home answers as changed publishes nothing, reads the control again, and keeps the draft", async () => {
  const { home, store } = opened({
    "canvas.read": ({ of }: { of?: object }) => (of ? page(8, [form("face-2", FIELDS, { changed: 8 })]) : page(4, [form("face-1")])),
    "canvas.act": { changed: { revision: 8 } },
  });
  await settle();
  store.fill("signup", "name", { words: "Ana" });
  assert.equal(await store.send("signup", "face-1"), "changed");
  assert.deepEqual(home.asked("canvas.read").at(-1), { thread: THREAD, of: { nodes: ["signup"] } });
  assert.deepEqual([store.view("signup")?.face, store.draft("signup")?.values, store.draft("signup")?.earlier], ["face-2", { name: { words: "Ana" } }, true]);
});

test("a control says what was done with the face of the view that was drawn, and never with one it did not show", async () => {
  const button = view("go", { button: { label: "Go" } }, { face: "f-1" });
  const { home, store } = opened({ "canvas.read": page(4, [button]), "canvas.act": { acted: { revision: 5, told: true } } });
  await settle();
  assert.equal(await store.act("go", "f-1", { pressed: {} }), "acted");
  assert.deepEqual(home.asked("canvas.act"), [{ thread: THREAD, node: "go", seen: "f-1", did: { pressed: {} } }]);
  home.says("canvas.changes", batch(6, [{ ...button, face: "f-2", changed: 6 }]));
  assert.equal(await store.act("go", "f-1", { pressed: {} }), "changed");
  assert.equal(home.asked("canvas.act").length, 1);
});

test("a node's place is its rectangle out of its containers' spaces, and a container is read before what it holds", async () => {
  const nodes = [view("card", { card: { title: "Plan" } }, { rect: { x: 100, y: 50, w: 320, h: 200 } }), view("inner", { note: { text: "n" } }, { inside: "card", rect: { x: 16, y: 60, w: 100, h: 40 } }), view("first", { shape: { form: "ellipse" } }, { order: -1, rect: { x: 0, y: 0, w: 10, h: 10 } })];
  const { store } = opened({ "canvas.read": page(2, nodes) });
  await settle();
  assert.deepEqual(store.place("inner"), { x: 116, y: 110, w: 100, h: 40 });
  assert.deepEqual([...store.outline()].map(({ view: of, depth }) => [of.node, depth]), [["first", 0], ["card", 0], ["inner", 1]]);
});
