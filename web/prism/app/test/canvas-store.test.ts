// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A canvas as one screen holds it: pages and a stream merged by one rule,
// readings that start over, a hand's edits and what becomes of them, and
// what a person types into a form before they send it.

import assert from "node:assert/strict";
import { test } from "node:test";
import { fixtureDigest } from "../../test/fixture-names.ts";

import { DESK, preflightCanvas } from "../src/canvas/preflight.ts";
import { CanvasStore, type Notice, type Told, whyNot } from "../src/canvas/store.ts";
import type { Asset, FormField, NodeView } from "../src/canvas/types.ts";
import { FakeHome, THREAD, batch, later, page, settle, view } from "./canvas.ts";
import { refusal } from "./home.ts";

const note = (node: string, text: string, changed = 1, more: Partial<NodeView> = {}) => view(node, { note: { text } }, { changed, rect: { x: 0, y: 0, w: 200, h: 200 }, ...more });
const seen = (store: CanvasStore, node: string) => ({ made: store.view(node)?.made ?? 0, face: store.view(node)?.face });
const textOf = (store: CanvasStore, node: string) => (store.view(node)?.is as { note?: { text: string } } | undefined)?.note?.text;

function opened(answers: Record<string, unknown>) {
  const home = new FakeHome(answers);
  const notices: Notice[] = [];
  const told: Told[] = [];
  const store = new CanvasStore(home, THREAD, (notice) => notices.push(notice), (person) => person === "per_me");
  store.watch((change) => told.push(change));
  store.open();
  return { home, store, notices, told };
}

const FIELDS: FormField[] = [
  { key: "name", label: "Your name", asks: "words", needed: true },
  { key: "size", label: "Size", asks: "one", choices: ["Small", "Large"] },
  { key: "news", label: "Send me news", asks: "yes_or_no" },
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
  const { home, store, told } = opened({ "canvas.read": page(4, [form(fixtureDigest(1), FIELDS, { made: 2, changed: 4 })]) });
  await settle();
  store.fill("signup", seen(store, "signup"), "name", { words: "Ana" });
  home.says("canvas.changes", batch(6, [form(fixtureDigest(1), FIELDS, { made: 6, changed: 6 })], [{ node: "signup", at: 5 }]));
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
  assert.deepEqual([store.standing, store.trouble], ["over", "You can no longer read this canvas. Ask someone who can to give you access again."]);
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
  // What was done while the first flew was done over it: it goes out against the revision the first made.
  assert.deepEqual(home.asked("canvas.apply")[1], { thread: THREAD, base: 5, ops: [{ set: { node: "b", name: "B", rect: { x: 2, y: 2, w: 200, h: 200 } } }] });
  // It stays where the hand put it until the stream brings the revision that wrote it.
  assert.deepEqual(store.view("a")?.rect, { x: 50, y: 60, w: 200, h: 200 });
  home.says("canvas.changes", batch(5, [note("a", "a", 5, { rect: { x: 50, y: 60, w: 200, h: 200 } })]));
  assert.deepEqual([store.view("a")?.rect, store.view("a")?.changed], [{ x: 50, y: 60, w: 200, h: 200 }, 5]);
});

test("what is let go of over something lies over it at once, until the home says so, or that it is not kept", async () => {
  const rect = { x: 0, y: 0, w: 200, h: 200 };
  const nodes = [note("a", "a", 4, { order: 10 }), note("b", "b", 4, { order: 20 }), note("box", "box", 4, { order: 30 }), note("last", "last", 4, { order: 40 })];
  const order = (of: { inside(): readonly { node: string }[] }) => of.inside().map(({ node }) => node);
  const answers = [later<unknown>(), later<unknown>()];
  let applies = 0;
  const { home, store } = opened({ "canvas.read": page(4, nodes), "canvas.apply": () => answers[applies++]?.promise });
  await settle();
  const drops = (node: string, after: string) => {
    store.hold(node, rect);
    void store.write([{ set: { node, rect } }, { place: { node, at: { after } } }]);
  };
  drops("a", "box");
  drops("b", "a");
  assert.deepEqual(order(store), ["box", "a", "b", "last"]);
  // Taken up again meanwhile it stays over what it was put over.
  store.hold("a", { ...rect, x: 9 });
  assert.deepEqual(order(store), ["box", "a", "b", "last"]);
  store.hold("a", rect);
  void store.write([{ set: { node: "a", rect } }]);
  await settle();
  answers[0]?.resolve({ applied: { revision: 5, replaced: [], more: 0 } });
  await settle();
  home.says("canvas.changes", batch(5, [note("a", "a", 5, { order: 35 })]));
  assert.deepEqual(order(store), ["box", "a", "b", "last"]);
  // The second is not kept: it is back where the home has it.
  answers[1]?.resolve({ changed: { revision: 5, newer: [], more: 0 } });
  await settle();
  assert.deepEqual(order(store), ["b", "box", "a", "last"]);
});

/** A canvas with `a`, `b`, `c`, a box and one more, one above another, whose home answers when it is told to. */
async function layered() {
  const rect = { x: 0, y: 0, w: 200, h: 200 };
  const answers: ReturnType<typeof later<unknown>>[] = [];
  const apply = () => {
    const answer = later<unknown>();
    answers.push(answer);
    return answer.promise;
  };
  const { home, store } = opened({ "canvas.read": page(4, ["a", "b", "c", "box", "last"].map((node, at) => note(node, node, 4, { order: 10 * at }))), "canvas.apply": apply });
  await settle();
  /** Lets go of `nodes`, which were picked out in that order, over what `places` says. */
  const drops = (nodes: string[], ...places: [node: string, after: string][]) => {
    for (const node of nodes) store.hold(node, rect);
    void store.write([...nodes.map((node) => ({ set: { node, rect } })), ...places.map(([node, after]) => ({ place: { node, at: { after } } }))]);
  };
  const answered = async (nth: number, answer: unknown) => {
    answers[nth]?.resolve(answer);
    await settle();
  };
  const sent = () => (home.asked("canvas.apply").at(-1) as { ops: unknown[] }).ops;
  const order = () => store.inside().map(({ node }) => node).join(" ");
  return { home, store, drops, answered, sent, order, rect };
}
const NO = { changed: { revision: 4, newer: [], more: 0 } };

test("what is let go of is shown in the order its home will have it in, whichever was picked out first and however often it is put over another", async () => {
  for (const picked of [["a", "b"], ["b", "a"]]) {
    const { drops, order } = await layered();
    drops(picked, ["a", "box"], ["b", "a"]);
    assert.equal(order(), "c box a b last");
  }
  const { home, drops, answered, order } = await layered();
  drops(["a"], ["a", "box"]);
  drops(["b"], ["b", "a"]);
  drops(["a"], ["a", "b"]);
  assert.equal(order(), "c box b a last");
  // The first is on the screen as the home's, and the others are still to come.
  await answered(0, { applied: { revision: 5, replaced: [], more: 0 } });
  home.says("canvas.changes", batch(5, [note("a", "a", 5, { order: 35 })]));
  assert.equal(order(), "c box b a last");
});

test("what was taken up again stays over what it lay on, though the home did not keep its first place", async () => {
  const { drops, answered, sent, order, rect } = await layered();
  drops(["a"], ["a", "box"]);
  drops(["a"]);
  await answered(0, NO);
  assert.equal(order(), "b c box a last");
  assert.deepEqual(sent(), [{ place: { node: "a", at: { after: "box" } } }, { set: { node: "a", rect } }]);
  await answered(1, NO);
  assert.equal(order(), "a b c box last");
});

test("what is still in the hand when its place is not kept is where the home has it, to be put over what it is let go of over", async () => {
  const { store, drops, answered, order, rect } = await layered();
  drops(["a"], ["a", "box"]);
  store.hold("a", { ...rect, x: 9 });
  await answered(0, NO);
  assert.equal(order(), "a b c box last");
});

test("what was let go of over something whose place is not kept lies over what was under that", async () => {
  const { drops, answered, sent, order, rect } = await layered();
  drops(["a"], ["a", "box"]);
  drops(["b"], ["b", "a"]);
  await answered(0, NO);
  assert.equal(order(), "a c box b last");
  assert.deepEqual(sent(), [{ set: { node: "b", rect } }, { place: { node: "b", at: { after: "box" } } }]);
  // What was under it itself stays where it is.
  const turns = await layered();
  turns.drops(["b"], ["b", "a"]);
  turns.drops(["a"], ["a", "b"]);
  await turns.answered(0, NO);
  assert.equal(turns.order(), "a b c box last");
  assert.deepEqual(turns.sent().at(-1), { place: { node: "a", at: {} } });
  // Of two that were moved together, the one that is taken up again goes on alone.
  const two = await layered();
  two.drops(["a", "b"], ["a", "box"], ["b", "a"]);
  two.drops(["b"]);
  await two.answered(0, NO);
  assert.equal(two.order(), "a c box b last");
});

test("nothing that waits is put over what the home says is gone", async () => {
  const { drops, answered, sent } = await layered();
  drops(["a"], ["a", "box"]);
  drops(["a"]);
  await answered(0, { changed: { revision: 4, newer: [{ node: "box", what: "gone", revision: 4, by: { person: "per_ben", through: "hand" } }], more: 0 } });
  assert.deepEqual(sent()[0], { place: { node: "a", at: { after: "c" } } });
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
    ["Your change wasn’t kept: it was locked.", "per_ben"],
    ["Your change wasn’t kept: it became something else.", "per_ben"],
    ["3 more of your changes weren’t kept.", undefined],
  ]);
  assert.deepEqual(["gone", "there", "place", "rows.r7"].map(whyNot), ["it was removed", "something of that name is there already", "it was moved somewhere else", "its rows r7 was changed in the meantime"]);
});

test("out of reach nothing is written: the edit is refused here and nothing is kept for later", async () => {
  const { home, store, notices } = opened({ "canvas.read": page(4, [note("a", "a", 4)]) });
  await settle();
  store.away = true;
  store.hold("a", { x: 5, y: 5, w: 200, h: 200 });
  store.write([{ set: { node: "a", rect: { x: 5, y: 5, w: 200, h: 200 } } }]);
  assert.equal(await store.act("a", { made: 1, face: undefined }, { pressed: {} }), "changed");
  await settle();
  assert.deepEqual([home.asked("canvas.apply"), store.view("a")?.rect, notices.length], [[], { x: 0, y: 0, w: 200, h: 200 }, 1]);
});

test("a writing says how it ended once its own batch is answered, or as soon as any of it will not be written", async () => {
  const answers = [later<unknown>(), later<unknown>(), later<unknown>()];
  let applies = 0;
  const { home, store } = opened({ "canvas.read": page(4, [note("a", "a", 4), note("b", "b", 4)]), "canvas.apply": () => answers[applies++]?.promise });
  await settle();
  const ends = new Map<string, string | undefined>();
  const writes = (what: string, node: string, made?: number) => void store.write([{ set: { node, name: what } }], made === undefined ? undefined : new Map([[node, made]])).then((unkept) => ends.set(what, unkept));
  writes("first", "a");
  writes("second", "a");
  writes("of b", "b");
  writes("of another b", "b", 9);
  await settle();
  assert.deepEqual([...ends], [["of another b", "Your change wasn’t kept: it became something else."]]);
  // The node it waited to change is removed: it will not be written, and the one beside it still will.
  home.says("canvas.changes", batch(5, [], [{ node: "b", at: 5 }]));
  await settle();
  assert.deepEqual([...ends].slice(1), [["of b", "Your change wasn’t kept: it was removed."]]);
  answers[0]?.resolve({ applied: { revision: 6, replaced: [], more: 0 } });
  await settle();
  assert.deepEqual([[...ends].slice(2), home.asked("canvas.apply").length], [[["first", undefined]], 2]);
  answers[1]?.resolve({ changed: { revision: 6, newer: [], more: 0 } });
  await settle();
  assert.deepEqual([...ends].slice(3), [["second", "This canvas changed in the meantime, and your change wasn’t made. Make it again."]]);
  // A reading that ends leaves nobody waiting: neither for what is on its way, nor for what never went.
  writes("on its way", "a");
  writes("waiting", "a");
  store.open();
  await settle();
  const unknown = "This CYFR didn’t say whether your change was made. Check whether it is there.";
  assert.deepEqual([[...ends].slice(4), home.asked("canvas.apply").length], [[["on its way", unknown], ["waiting", unknown]], 3]);
});

test("a form is private until it is sent: typing calls nothing, and sending is one act with every field and the face that was on the screen", async () => {
  const { home, store } = opened({ "canvas.read": page(4, [form(fixtureDigest(1))]), "canvas.act": { acted: { revision: 5, told: true } } });
  await settle();
  const before = home.calls.length;
  store.fill("signup", seen(store, "signup"), "name", { words: "Ana" });
  store.fill("signup", seen(store, "signup"), "size", { picked: [1] });
  store.fill("signup", seen(store, "signup"), "news", { yes: false });
  assert.equal(home.calls.length, before);
  assert.equal(await store.send("signup", { made: store.view("signup")?.made ?? 0, face: fixtureDigest(1) }), "acted");
  assert.deepEqual(home.asked("canvas.act"), [{ thread: THREAD, node: "signup", seen: fixtureDigest(1), did: { sent: [{ key: "name", value: { words: "Ana" } }, { key: "size", value: { picked: [1] } }, { key: "news", value: { yes: false } }] } }]);
  assert.equal(store.draft("signup"), undefined);
  // What is needed and missing is said here, and nothing is sent.
  assert.equal(await store.send("signup", { made: store.view("signup")?.made ?? 0, face: fixtureDigest(1) }), "refused");
  assert.deepEqual([store.draft("signup")?.trouble, home.asked("canvas.act").length], ["Still needed: Your name.", 1]);
});

test("what is filled in in a form lies with the thread: another view of its canvas finds it, and a reading that starts over there keeps none of it", async () => {
  const answers = { "canvas.read": page(4, [form(fixtureDigest(1))]), "canvas.act": { acted: { revision: 5, told: true } } };
  const kept = new Map();
  const first = new CanvasStore(new FakeHome(answers), THREAD, () => {}, () => false, kept);
  first.open();
  await settle();
  first.fill("signup", seen(first, "signup"), "name", { words: "Ana" });
  first.end();
  // The thread is opened again: the form is read anew, and what was typed for it stands in it.
  const home = new FakeHome(answers);
  const again = new CanvasStore(home, THREAD, () => {}, () => false, kept);
  again.open();
  await settle();
  assert.deepEqual([...(again.draft("signup")?.values ?? [])], [["name", { words: "Ana" }]]);
  assert.equal(await again.send("signup", seen(again, "signup") as never), "acted");
  assert.deepEqual([home.asked("canvas.act").at(-1)?.did, kept.size], [{ sent: [{ key: "name", value: { words: "Ana" } }] }, 0]);
  // A reading that starts over in the same view is another: what was typed under the one before is not its own.
  again.fill("signup", seen(again, "signup"), "name", { words: "Ben" });
  again.open();
  await settle();
  assert.equal(again.draft("signup"), undefined);
  // A form that was sent, and left before the home answered, is not found filled in by whoever opens the thread again: it is sent once.
  for (const typedSince of [false, true]) {
    const slow = new FakeHome({ ...answers, "canvas.act": () => new Promise(() => {}) });
    const sent = new CanvasStore(slow, THREAD, () => {}, () => false, kept);
    sent.open();
    await settle();
    sent.fill("signup", seen(sent, "signup"), "name", { words: "Cy" });
    void sent.send("signup", seen(sent, "signup") as never);
    await settle();
    assert.equal(sent.draft("signup")?.sending, true);
    // What was typed into it since was sent to nobody, and is kept.
    if (typedSince) sent.fill("signup", seen(sent, "signup"), "name", { words: "Cyd" });
    sent.end();
    const back = new CanvasStore(new FakeHome(answers), THREAD, () => {}, () => false, kept);
    back.open();
    await settle();
    assert.deepEqual([...(back.draft("signup")?.values ?? [])], typedSince ? [["name", { words: "Cyd" }]] : []);
    assert.equal(back.draft("signup")?.sending ?? false, false);
    back.end();
    kept.clear();
  }
});

test("a form that changes under a draft keeps what was typed, lays it against the new fields, and lists what has no field as not sent", async () => {
  const { home, store } = opened({ "canvas.read": page(4, [form(fixtureDigest(1))]), "canvas.act": { acted: { revision: 9, told: true } } });
  await settle();
  store.fill("signup", seen(store, "signup"), "name", { words: "Ana" });
  store.fill("signup", seen(store, "signup"), "size", { picked: [1] });
  store.fill("signup", seen(store, "signup"), "news", { yes: true });
  // The name stays, "Large" is no choice any more, and the last question is gone.
  const changed: FormField[] = [{ key: "name", label: "Full name", asks: "words", needed: true }, { key: "size", label: "Size", asks: "one", choices: ["Small"] }, { key: "age", label: "Age", asks: "figure" }];
  home.says("canvas.changes", batch(6, [form(fixtureDigest(2), changed, { changed: 6 })]));
  const draft = store.draft("signup");
  assert.deepEqual([draft?.earlier, Object.fromEntries(draft?.values ?? []), draft?.unsent], [true, { name: { words: "Ana" } }, [{ label: "Size", says: "Large" }, { label: "Send me news", says: "Yes" }]]);
  // A press that was aimed at the form as it was sends nothing. A fresh one, on the form as it is, does.
  assert.equal(await store.send("signup", { made: store.view("signup")?.made ?? 0, face: fixtureDigest(1) }), "changed");
  assert.equal(home.asked("canvas.act").length, 0);
  assert.equal(await store.send("signup", { made: store.view("signup")?.made ?? 0, face: fixtureDigest(2) }), "acted");
  assert.deepEqual(home.asked("canvas.act")[0]?.did, { sent: [{ key: "name", value: { words: "Ana" } }] });
});

test("an act the home answers as changed publishes nothing, reads the control again, and keeps the draft", async () => {
  const { home, store } = opened({
    "canvas.read": ({ of }: { of?: object }) => (of ? page(8, [form(fixtureDigest(2), FIELDS, { changed: 8 })]) : page(4, [form(fixtureDigest(1))])),
    "canvas.act": { changed: { revision: 8 } },
  });
  await settle();
  store.fill("signup", seen(store, "signup"), "name", { words: "Ana" });
  assert.equal(await store.send("signup", { made: store.view("signup")?.made ?? 0, face: fixtureDigest(1) }), "changed");
  assert.deepEqual(home.asked("canvas.read").at(-1), { thread: THREAD, of: { nodes: ["signup"] } });
  assert.deepEqual([store.view("signup")?.face, Object.fromEntries(store.draft("signup")?.values ?? []), store.draft("signup")?.earlier], [fixtureDigest(2), { name: { words: "Ana" } }, true]);
});

test("a control says what was done with the face of the view that was drawn, and never with one it did not show", async () => {
  const button = view("go", { button: { label: "Go" } }, { face: fixtureDigest(16) });
  const { home, store } = opened({ "canvas.read": page(4, [button]), "canvas.act": { acted: { revision: 5, told: true } } });
  await settle();
  assert.equal(await store.act("go", { made: 1, face: fixtureDigest(16) }, { pressed: {} }), "acted");
  assert.deepEqual(home.asked("canvas.act"), [{ thread: THREAD, node: "go", seen: fixtureDigest(16), did: { pressed: {} } }]);
  home.says("canvas.changes", batch(6, [{ ...button, face: fixtureDigest(17), changed: 6 }]));
  assert.equal(await store.act("go", { made: 1, face: fixtureDigest(16) }, { pressed: {} }), "changed");
  assert.equal(home.asked("canvas.act").length, 1);
});

test("a node's place is its rectangle out of its containers' spaces, and a container is read before what it holds", async () => {
  const nodes = [view("box", { box: { title: "Plan" } }, { rect: { x: 100, y: 50, w: 320, h: 200 } }), view("inner", { note: { text: "n" } }, { inside: "box", rect: { x: 16, y: 60, w: 100, h: 40 } }), view("first", { shape: { form: "ellipse" } }, { order: -1, rect: { x: 0, y: 0, w: 10, h: 10 } })];
  const { store } = opened({ "canvas.read": page(2, nodes) });
  await settle();
  assert.deepEqual(store.place("inner"), { x: 116, y: 110, w: 100, h: 40 });
  assert.deepEqual([...store.outline()].map(({ view: of, depth }) => [of.node, depth]), [["first", 0], ["box", 0], ["inner", 1]]);
});

test("an edit that waits is never written to another node of the same name, nor one made of a node that is another by now", async () => {
  const first = later<unknown>();
  let applies = 0;
  const { home, store, notices } = opened({ "canvas.read": page(4, [note("a", "a", 4), note("b", "b", 4)]), "canvas.apply": () => (++applies === 1 ? first.promise : { applied: { revision: 9, replaced: [], more: 0 } }) });
  await settle();
  store.write([{ set: { node: "a", rect: { x: 1, y: 1, w: 200, h: 200 } } }]);
  // This one waits for the first, and while it does, `b` is removed and another `b` is made.
  store.hold("b", { x: 7, y: 7, w: 200, h: 200 });
  store.write([{ set: { node: "b", rect: { x: 7, y: 7, w: 200, h: 200 } } }]);
  home.says("canvas.changes", batch(6, [note("b", "another b", 6, { made: 6 })], [{ node: "b", at: 5 }]));
  assert.deepEqual(store.view("b")?.rect, { x: 0, y: 0, w: 200, h: 200 });
  first.resolve({ applied: { revision: 7, replaced: [], more: 0 } });
  await settle();
  assert.deepEqual([home.asked("canvas.apply").length, notices.map(({ node, says }) => [node, says])], [1, [["b", "Your change wasn’t kept: it became something else."]]]);

  // A hand that took the first `b` and lets go now writes nothing either: what it saw is not what is there.
  store.write([{ set: { node: "b", rect: { x: 9, y: 9, w: 200, h: 200 } } }], new Map([["b", 1]]));
  store.write([{ set: { node: "gone", name: "x" } }]);
  await settle();
  assert.deepEqual([home.asked("canvas.apply").length, notices.slice(1).map(({ node, says }) => [node, says])], [1, [["b", "Your change wasn’t kept: it became something else."], ["gone", "Your change wasn’t kept: it was removed."]]]);
  // The node that is there is written as itself, against the revision that was on the screen when the hand moved it.
  store.write([{ set: { node: "b", rect: { x: 9, y: 9, w: 200, h: 200 } } }], new Map([["b", 6]]));
  await settle();
  assert.deepEqual(home.asked("canvas.apply")[1], { thread: THREAD, base: 6, ops: [{ set: { node: "b", rect: { x: 9, y: 9, w: 200, h: 200 } } }] });
});

test("an edit that waited is not sent once the home is out of reach: it is taken back, and said", async () => {
  const first = later<unknown>();
  const { home, store, notices } = opened({ "canvas.read": page(4, [note("a", "a", 4), note("b", "b", 4)]), "canvas.apply": () => first.promise });
  await settle();
  store.write([{ set: { node: "a", name: "A" } }]);
  store.hold("b", { x: 7, y: 7, w: 200, h: 200 });
  store.write([{ set: { node: "b", rect: { x: 7, y: 7, w: 200, h: 200 } } }]);
  store.away = true;
  first.resolve({ applied: { revision: 5, replaced: [], more: 0 } });
  await settle();
  assert.deepEqual([home.asked("canvas.apply").length, store.view("b")?.rect, notices.at(-1)?.says], [1, { x: 0, y: 0, w: 200, h: 200 }, "This CYFR can’t be reached. Nothing was changed."]);
});

test("what is typed into a form goes to the form it was typed into: never to another node of its name, and to a changed form only as written for an earlier one", async () => {
  const { home, store } = opened({ "canvas.read": page(4, [form(fixtureDigest(1), FIELDS, { made: 2, changed: 4 })]) });
  await settle();
  const old = seen(store, "signup");
  // The form is removed and another of its name is made while an input method still composes in the first.
  home.says("canvas.changes", batch(6, [form(fixtureDigest(9), FIELDS, { made: 6, changed: 6 })], [{ node: "signup", at: 5 }]));
  store.fill("signup", old, "name", { words: "composed on the one before" });
  assert.equal(store.draft("signup"), undefined);

  // The same node with another face: what is typed is kept where the form still asks it, and marked.
  const before = seen(store, "signup");
  home.says("canvas.changes", batch(7, [form(fixtureDigest(10), [{ key: "name", label: "Full name", asks: "words" }, { key: "size", label: "Size", asks: "one", choices: ["Large", "Huge"] }], { made: 6, changed: 7 })]));
  store.fill("signup", before, "name", { words: "Ana" });
  store.fill("signup", before, "news", { yes: true });
  // What was picked was the second of the choices on the screen. The form lists it first.
  store.fill("signup", before, "size", { picked: [1] }, ["Small", "Large"]);
  const draft = store.draft("signup");
  assert.deepEqual([draft?.earlier, Object.fromEntries(draft?.values ?? []), draft?.unsent, draft?.face], [true, { name: { words: "Ana" }, size: { picked: [0] } }, [{ label: "news", says: "Yes" }], fixtureDigest(10)]);
});

test("a read that was on its way when a node was removed cannot bring it back, however late its answer is merged", async () => {
  const again = later<unknown>();
  const { home, store } = opened({
    "canvas.read": ({ of }: { of?: object }) => (of ? again.promise : page(1, [note("a", "a", 1), note("b", "b", 1)])),
    "canvas.apply": { changed: { revision: 2, newer: [{ node: "a", what: "text", revision: 2, by: { person: "per_ben", through: "hand" } }], more: 0 } },
  });
  await settle();
  store.write([{ set: { node: "a", name: "mine" } }]);
  await settle();
  // The node is read again as it stood at revision 2. Before that answer comes, the stream removes it at 3.
  home.says("canvas.changes", batch(3, [], [{ node: "a", at: 3 }]));
  assert.equal(store.view("a"), undefined);
  again.resolve(page(2, [note("a", "as it was at two", 2)]));
  await settle();
  assert.deepEqual([store.view("a"), store.size], [undefined, 1]);
});

test("a reading that is over stays over, whatever of it comes late, until it is opened again whole", async () => {
  const second = later<unknown>();
  let reads = 0;
  const { home, store } = opened({ "canvas.read": () => (++reads === 1 ? page(3, [note("a", "a", 3)], { next: "a" }) : reads === 2 ? second.promise : page(8, [note("z", "z", 8)])) });
  await settle();
  home.ends("canvas.changes", "revoked");
  second.resolve(page(3, [note("b", "b", 3)]));
  await settle();
  assert.deepEqual([store.standing, store.trouble, store.view("b")], ["over", "You can no longer read this canvas. Ask someone who can to give you access again.", undefined]);
  store.open();
  await settle();
  assert.deepEqual([store.standing, store.size, textOf(store, "z")], ["live", 1, "z"]);
});

test("a reading that starts over keeps no draft, and an edit of the one before neither lands in it nor holds up its own", async () => {
  const old = later<unknown>();
  let applies = 0;
  const { home, store } = opened({ "canvas.read": page(4, [form(fixtureDigest(1)), note("a", "a", 4)]), "canvas.apply": () => (++applies === 1 ? old.promise : { applied: { revision: 9, replaced: [], more: 0 } }) });
  await settle();
  store.fill("signup", seen(store, "signup"), "name", { words: "Ana" });
  store.write([{ set: { node: "a", name: "before" } }]);
  await settle();
  home.says("canvas.changes", { reread: true });
  await settle();
  assert.deepEqual([store.standing, store.draft("signup")], ["live", undefined]);
  // The first edit is still on its way. One made in the new reading goes out all the same.
  store.write([{ set: { node: "a", name: "after" } }]);
  await settle();
  assert.deepEqual(home.asked("canvas.apply").map(({ ops }) => ops[0].set.name), ["before", "after"]);
  old.resolve({ applied: { revision: 5, replaced: [], more: 0 } });
  await settle();
  assert.equal(home.asked("canvas.apply").length, 2);
});

test("an answer to an earlier sending leaves what was typed since, and never the draft of another node of the name", async () => {
  const sent = later<unknown>();
  const { home, store } = opened({ "canvas.read": page(4, [form(fixtureDigest(1), FIELDS, { made: 2, changed: 4 })]), "canvas.act": () => sent.promise });
  await settle();
  store.fill("signup", seen(store, "signup"), "name", { words: "Ana" });
  const sending = store.send("signup", seen(store, "signup"));
  await settle();
  store.fill("signup", seen(store, "signup"), "name", { words: "Ana Maria" });
  sent.resolve({ acted: { revision: 5, told: true } });
  assert.equal(await sending, "acted");
  assert.deepEqual(Object.fromEntries(store.draft("signup")?.values ?? []), { name: { words: "Ana Maria" } });

  // The form is replaced while a sending flies, and its person fills in the new one.
  const again = later<unknown>();
  home.answers["canvas.act"] = () => again.promise;
  const second = store.send("signup", seen(store, "signup"));
  await settle();
  home.says("canvas.changes", batch(7, [form(fixtureDigest(7), FIELDS, { made: 7, changed: 7 })], [{ node: "signup", at: 6 }]));
  store.fill("signup", seen(store, "signup"), "name", { words: "for the new form" });
  again.resolve({ acted: { revision: 8, told: true } });
  await second;
  assert.deepEqual([store.draft("signup")?.made, Object.fromEntries(store.draft("signup")?.values ?? [])], [7, { name: { words: "for the new form" } }]);
});

test("a question that takes one answer where it took several keeps none of them, and nothing a form no longer shows is sent", async () => {
  const days: FormField[] = [{ key: "days", label: "Days", asks: "many", choices: ["Monday", "Tuesday", "Wednesday"] }, { key: "name", label: "Name", asks: "words" }];
  const { home, store } = opened({ "canvas.read": page(4, [form(fixtureDigest(1), days)]), "canvas.act": { acted: { revision: 9, told: true } } });
  await settle();
  store.fill("signup", seen(store, "signup"), "days", { picked: [0, 1, 2] });
  store.fill("signup", seen(store, "signup"), "name", { words: "Ana" });
  // Still several, but the first choice is gone: the others stay, each at the place it has among those that are left.
  home.says("canvas.changes", batch(5, [form(fixtureDigest(2), [{ ...(days[0] as FormField), choices: ["Tuesday", "Wednesday"] }, days[1] as FormField], { changed: 5 })]));
  assert.deepEqual([store.draft("signup")?.values.get("days"), store.draft("signup")?.unsent], [{ picked: [0, 1] }, [{ label: "Days", says: "Monday" }]]);
  // Now it takes one alone: neither of the two is the one, so neither stays.
  home.says("canvas.changes", batch(6, [form(fixtureDigest(3), [{ ...(days[0] as FormField), asks: "one" }, days[1] as FormField], { changed: 6 })]));
  assert.deepEqual([Object.fromEntries(store.draft("signup")?.values ?? []), store.draft("signup")?.unsent.at(-1)], [{ name: { words: "Ana" } }, { label: "Days", says: "Tuesday, Wednesday" }]);
  assert.equal(await store.send("signup", seen(store, "signup")), "acted");
  assert.deepEqual(home.asked("canvas.act")[0]?.did, { sent: [{ key: "name", value: { words: "Ana" } }] });
});

test("an edit that waits keeps the revision it was made at when something unseen may lie before the first edit's own, whichever comes first", async () => {
  // The screen shows revision 4. An edit of `a` flies and one of `b` waits. A collaborator replaces `b` at 5, and the first edit lands at 6.
  const replaced = batch(5, [note("b", "theirs", 5, { made: 5 })], [{ node: "b", at: 5 }]);
  for (const first of ["the acknowledgement", "the replacement"] as const) {
    const flying = later<unknown>();
    let applies = 0;
    const { home, store, notices } = opened({ "canvas.read": page(4, [note("a", "a", 4), note("b", "b", 4)]), "canvas.apply": () => (++applies === 1 ? flying.promise : { changed: { revision: 6, newer: [{ node: "b", what: "gone", revision: 5, by: { person: "per_ben", through: "hand" } }], more: 0 } }) });
    await settle();
    store.write([{ set: { node: "a", name: "A" } }]);
    store.write([{ set: { node: "b", name: "B" } }]);
    if (first === "the replacement") home.says("canvas.changes", replaced);
    flying.resolve({ applied: { revision: 6, replaced: [], more: 0 } });
    await settle();
    if (first === "the replacement") {
      // The screen saw `b` become another node: what waited for the first one is dropped here.
      assert.deepEqual([home.asked("canvas.apply").length, notices.map(({ node }) => node)], [1, ["b"]], first);
      continue;
    }
    // The screen has not seen revision 5. The edit of `b` goes out against 4, the revision it was made at, so the home can say what was newer.
    assert.deepEqual(home.asked("canvas.apply")[1], { thread: THREAD, base: 4, ops: [{ set: { node: "b", name: "B" } }] }, first);
    assert.deepEqual(notices.map(({ node, says }) => [node, says]), [["b", "Your change wasn’t kept: it was removed."]], first);
    home.says("canvas.changes", replaced);
    assert.equal(textOf(store, "b"), "theirs", first);
  }
});

test("an edit that waits goes out against the first edit's revision only when that is the very next one, and the first changed nothing but what it named", async () => {
  const bases = async (first: object, applied: number) => {
    const flying = later<unknown>();
    let applies = 0;
    const { home, store } = opened({ "canvas.read": page(4, [note("a", "a", 4), note("b", "b", 4)]), "canvas.apply": () => (++applies === 1 ? flying.promise : { applied: { revision: 9, replaced: [], more: 0 } }) });
    await settle();
    store.write([first as never]);
    store.write([{ set: { node: "b", name: "B" } }]);
    flying.resolve({ applied: { revision: applied, replaced: [], more: 0 } });
    await settle();
    return home.asked("canvas.apply")[1]?.base;
  };
  assert.equal(await bases({ set: { node: "a", name: "A" } }, 5), 5);
  assert.equal(await bases({ set: { node: "a", name: "A" } }, 6), 4);
  // A removal takes with it whatever held on to the node: more than it named may have changed.
  assert.equal(await bases({ remove: "a" }, 5), 4);
  assert.equal(await bases({ undo: 3 }, 5), 4);
});

test("a reading that ends while its last page is on its way back is over, and stays over", async () => {
  const { home, store } = opened({ "canvas.read": ({ after }: { after?: string }) => (after === undefined ? page(3, [note("a", "a", 3)], { next: "a" }) : page(3, [note("b", "b", 3)])) });
  // The seat is lost in the very moment the last page is merged.
  store.watch((told) => told.nodes.has("b") && home.ends("canvas.changes", "revoked"));
  await settle();
  assert.deepEqual([store.standing, store.trouble], ["over", "You can no longer read this canvas. Ask someone who can to give you access again."]);
});

test("an answer to something said in a reading that is over says nothing of the reading there is", async () => {
  const sent = later<unknown>();
  const pressed = later<unknown>();
  let acts = 0;
  const go = view("go", { button: { label: "Go" } }, { face: fixtureDigest(16) });
  const { home, store, notices } = opened({ "canvas.read": page(4, [form(fixtureDigest(1)), go]), "canvas.act": () => (++acts === 1 ? sent.promise : pressed.promise) });
  await settle();
  store.fill("signup", seen(store, "signup"), "name", { words: "Ana" });
  const sending = store.send("signup", seen(store, "signup"));
  const pressing = store.act("go", seen(store, "go"), { pressed: {} });
  await settle();
  home.says("canvas.changes", { reread: true });
  await settle();
  // The same form is there again, in a new reading, and its person types into it.
  store.fill("signup", seen(store, "signup"), "name", { words: "typed in the new reading" });
  sent.resolve({ acted: { revision: 5, told: true } });
  pressed.resolve(new Error("the home fell over"));
  assert.deepEqual([await sending, await pressing], ["over", "over"]);
  assert.deepEqual([Object.fromEntries(store.draft("signup")?.values ?? []), store.draft("signup")?.sending, notices], [{ name: { words: "typed in the new reading" } }, false, []]);
});

test("what a question no longer takes in its form is never sent: a day is a day, and a figure a figure", async () => {
  const fields: FormField[] = [{ key: "who", label: "Who", asks: "words" }, { key: "much", label: "How much", asks: "words" }];
  const { home, store } = opened({ "canvas.read": page(4, [form(fixtureDigest(1), fields)]), "canvas.act": { acted: { revision: 9, told: true } } });
  await settle();
  store.fill("signup", seen(store, "signup"), "who", { words: "Ana" });
  store.fill("signup", seen(store, "signup"), "much", { words: "12.50" });
  // The first question now asks for a day, which no date field could show "Ana" as. The second asks for a figure, which "12.50" is.
  home.says("canvas.changes", batch(5, [form(fixtureDigest(2), [{ key: "who", label: "When", asks: "date" }, { key: "much", label: "How much", asks: "figure" }], { changed: 5 })]));
  assert.deepEqual([Object.fromEntries(store.draft("signup")?.values ?? []), store.draft("signup")?.unsent], [{ much: { words: "12.50" } }, [{ label: "Who", says: "Ana" }]]);
  assert.equal(await store.send("signup", seen(store, "signup")), "acted");
  assert.deepEqual(home.asked("canvas.act")[0]?.did, { sent: [{ key: "much", value: { words: "12.50" } }] });

  // What its person types into the question as it stands is kept as typed, and said to be no day when they send it.
  store.fill("signup", seen(store, "signup"), "who", { words: "2026-02-30" });
  assert.equal(await store.send("signup", seen(store, "signup")), "refused");
  assert.deepEqual([store.draft("signup")?.trouble, Object.fromEntries(store.draft("signup")?.values ?? []), home.asked("canvas.act").length], ["When isn’t a date.", { who: { words: "2026-02-30" } }, 1]);
  store.fill("signup", seen(store, "signup"), "who", { words: "2026-02-28" });
  assert.equal(await store.send("signup", seen(store, "signup")), "acted");
  assert.deepEqual(home.asked("canvas.act")[1]?.did, { sent: [{ key: "who", value: { words: "2026-02-28" } }] });
  // A figure has a point before its parts, and never a comma.
  store.fill("signup", seen(store, "signup"), "much", { words: "12,50" });
  assert.equal(await store.send("signup", seen(store, "signup")), "refused");
  assert.deepEqual([store.draft("signup")?.trouble, Object.fromEntries(store.draft("signup")?.values ?? []), home.asked("canvas.act").length], ["How much isn’t a number.", { much: { words: "12,50" } }, 2]);
});

test("a day there is none of is no day, and a draft that holds one does not stop the document from being merged", async () => {
  const { home, store } = opened({ "canvas.read": page(4, [form(fixtureDigest(1), [{ key: "when", label: "When", asks: "words" }]), note("a", "a", 4)]) });
  await settle();
  store.fill("signup", seen(store, "signup"), "when", { words: "2026-13-01" });
  home.says("canvas.changes", batch(5, [form(fixtureDigest(2), [{ key: "when", label: "When", asks: "date" }], { changed: 5 }), note("a", "after", 5)]));
  // The whole batch is taken: the form, the node after it, and the revision.
  assert.deepEqual([store.revision, store.view("signup")?.face, textOf(store, "a"), Object.fromEntries(store.draft("signup")?.values ?? []), store.draft("signup")?.unsent], [5, fixtureDigest(2), "after", {}, [{ label: "When", says: "2026-13-01" }]]);
});

test("a reading that ends in the moment a page of it is merged asks for no further page", async () => {
  const { home, store } = opened({ "canvas.read": ({ after }: { after?: string }) => page(3, [note(after === undefined ? "a" : `${after}x`, "n", 3)], { next: after === undefined ? "a" : `${after}x` }) });
  // The seat is lost as the second page is merged: there would be a third, and it is not asked for.
  store.watch((told) => told.nodes.has("ax") && home.ends("canvas.changes", "revoked"));
  await settle(8);
  assert.deepEqual([home.asked("canvas.read").length, store.standing], [2, "over"]);
});

test("a sending whose reading ends before it is done with its answer is not said to be sent, and keeps what was typed", async () => {
  const { home, store } = opened({ "canvas.read": page(4, [form(fixtureDigest(1))]), "canvas.act": { acted: { revision: 5, told: true } } });
  await settle();
  store.fill("signup", seen(store, "signup"), "name", { words: "Ana" });
  // The seat is lost after the home's answer was read, and before the sending has done anything with it.
  const act = store.act.bind(store);
  store.act = async (...said) => {
    const came = await act(...said);
    home.ends("canvas.changes", "revoked");
    return came;
  };
  assert.equal(await store.send("signup", seen(store, "signup")), "over");
  assert.deepEqual([store.standing, Object.fromEntries(store.draft("signup")?.values ?? []), store.draft("signup")?.sending], ["over", { name: { words: "Ana" } }, false]);
});

test("two edits of a node's rectangle that wait together are laid one on the other, side by side: neither takes what the other said", async () => {
  const first = later<unknown>();
  let applies = 0;
  const { home, store } = opened({ "canvas.read": page(4, [note("a", "a", 4), note("b", "b", 4)]), "canvas.apply": () => (++applies === 1 ? first.promise : { applied: { revision: 6, replaced: [], more: 0 } }) });
  await settle();
  store.write([{ set: { node: "b", name: "B" } }]);
  // While that flies, one edit says where the node is along, and another how far down and how wide.
  store.write([{ set: { node: "a", rect: { x: 50 } } }]);
  store.write([{ set: { node: "a", rect: { y: 60, w: 300 } } }]);
  // A later word of the same side replaces the earlier one, and what stands beside the rectangle is kept.
  store.write([{ set: { node: "a", locked: true, rect: { w: 320 } } }]);
  first.resolve({ applied: { revision: 5, replaced: [], more: 0 } });
  await settle();
  assert.deepEqual(home.asked("canvas.apply")[1]?.ops, [{ set: { node: "a", locked: true, rect: { x: 50, y: 60, w: 320 } } }]);
});

test("a change is taken only with assets that are assets: one that is empty, or says a hash or a size that is none, ends the reading with nothing of it taken", async () => {
  const good = { asset: "plate", blob: `sha256:${"ab".repeat(32)}`, media: "png", size: 64, texture_bytes: 256, width: 8, height: 8 };
  const facts = { drawn: 4, vertices: 4, geometry_bytes: 108, max_texture_edge: 0, nodes: 1, parts: 1, plays: 0, joints: 0, morphs: 0, surfaces: false, low: { x: 0, y: 0, z: 0 }, high: { x: 1, y: 1, z: 0 } };
  const wrong: unknown[] = [{}, { ...good, blob: "sha256:AB" }, { ...good, size: -1 }, { ...good, media: "gif" }, { ...good, asset: "Not A Name" }, { ...good, texture_bytes: 1.5 }, { ...good, more: 1 }, { ...good, width: 0 }, { ...good, height: 0 }, { ...good, width: 4097 }, { ...good, media: "glb", model: { ...facts, max_texture_edge: 4097 } }, { ...good, media: "glb", model: { ...facts, drawn: 1_000_001 } }, { ...good, media: "glb", model: {} }, { ...good, media: "glb", model: { ...facts, low: { x: 0, y: 0 } } }, { asset: "plate" }];
  for (const asset of [good, { ...good, media: "glb", model: facts }, ...wrong]) {
    const { home, store } = opened({ "canvas.read": page(4, [note("a", "a", 4)]) });
    await settle();
    (home.says as (stream: string, item: unknown) => void)("canvas.changes", { batch: { revision: 5, by: { person: "per_ana", through: "hand" }, at: 1, nodes: [{ ...note("a", "changed", 5), is: { image: { asset: "plate" } } }], gone: [], assets: [asset] } });
    const taken = !wrong.includes(asset);
    assert.deepEqual([store.standing, store.revision, store.assets().length, store.view("a")?.changed], taken ? ["live", 5, 1, 5] : ["fault", 4, 0, 4], JSON.stringify(asset));
  }
});

test("a canvas at its most files that names another in place of one counts what it names now, as a fresh reading does", async () => {
  const file = (nth: number): Asset => ({ asset: `pic_${String(nth).padStart(2, "0")}`, blob: `sha256:${String(nth).padStart(64, "0")}`, media: "png", size: 33, texture_bytes: 64, width: 4, height: 4 });
  const shows = (nth: number, asset: string, more: Partial<NodeView> = {}) => view(`n${nth}`, nth === 0 ? { solid: { form: "cuboid", material: { texture: asset } } } : { image: { asset } }, more);
  const first = Array.from({ length: DESK.assets }, (_, nth) => shows(nth, file(nth).asset));
  const { home, store } = opened({ "canvas.read": page(4, first, { assets: first.map((_, nth) => file(nth)) }) });
  await settle();
  // A material's picture is a file of the canvas as an image is.
  assert.deepEqual([store.assets().length, store.assets()[0]?.asset, preflightCanvas(store.assets(), [], DESK).assets.size], [64, "pic_00", 0]);
  // Two nodes come to name files the canvas did not have, in place of two it had.
  home.says("canvas.changes", batch(5, [shows(0, "pic_64", { changed: 5 }), shows(63, "pic_65", { changed: 5 })], [], [file(64), file(65)]));
  const after = store.assets().map(({ asset }) => asset);
  assert.deepEqual([after.length, after.includes("pic_00"), after.includes("pic_63"), after.slice(-2), preflightCanvas(store.assets(), [], DESK).assets.size], [64, false, false, ["pic_64", "pic_65"], 0]);
  // A reading begun anew holds the same.
  const fresh = opened({ "canvas.read": page(5, [shows(0, "pic_64"), ...first.slice(1, 63), shows(63, "pic_65")], { assets: [...first.slice(1, 63).map((_, nth) => file(nth + 1)), file(64), file(65)] }) });
  await settle();
  assert.deepEqual(fresh.store.assets(), store.assets());
});

const photo = (asset: string, digit: string, size: number): Asset => ({ asset, blob: `sha256:${digit.repeat(64)}`, media: "png", size, texture_bytes: size * 2, width: 4, height: 4 });
const image = (node: string, asset: string, changed: number) => view(node, { image: { asset } }, { changed });

test("a page that comes late brings no facts of a file its node names no more: a name used again stands for its new file, as a fresh reading has it", async () => {
  const late = later<unknown>();
  const { home, store } = opened({ "canvas.read": ({ after }: { after?: string }) => (after === undefined ? page(4, [note("a", "a")], { next: "a" }) : late.promise) });
  await settle();
  home.says("canvas.changes", batch(5, [image("pic", "y", 5)], [], [photo("y", "2", 20)]));
  home.says("canvas.changes", batch(6, [image("pic", "x", 6)], [], [photo("x", "3", 30)]));
  late.resolve(page(4, [image("pic", "x", 4)], { assets: [photo("x", "1", 10)] }));
  await settle();
  const fresh = opened({ "canvas.read": page(6, [note("a", "a"), image("pic", "x", 6)], { assets: [photo("x", "3", 30)] }) });
  await settle();
  assert.deepEqual([store.standing, store.asset("x"), store.assets()], ["live", photo("x", "3", 30), fresh.store.assets()]);
});

test("of two nodes that name one file, the one that changed last says what the name stands for, whichever is told first", async () => {
  const late = later<unknown>();
  const { home, store } = opened({ "canvas.read": ({ after }: { after?: string }) => (after === undefined ? page(4, [image("a", "y", 1)], { assets: [photo("y", "2", 20)], next: "a" }) : late.promise) });
  await settle();
  // An item tells a node as it is now: this one has the new file already, and the other node's leaving the old one is told next.
  home.says("canvas.changes", batch(5, [image("a", "x", 7)], [], [photo("x", "3", 30)]));
  late.resolve(page(4, [image("b", "x", 4)], { assets: [photo("x", "1", 10)] }));
  await settle();
  assert.deepEqual(store.assets(), [photo("x", "3", 30)]);
  home.says("canvas.changes", batch(6, [], [{ node: "b", at: 6 }]));
  assert.deepEqual(store.assets(), [photo("x", "3", 30)]);
});

test("a file is known for as long as a node names it, as its own or as a material's picture, and no longer", async () => {
  const box = (texture: string | undefined, changed: number) => view("box", { solid: { form: "cuboid", material: texture === undefined ? {} : { texture } } }, { changed });
  const { home, store } = opened({ "canvas.read": page(4, [image("pic", "f0", 1), box("f0", 1)], { assets: [photo("f0", "1", 10)] }) });
  await settle();
  const known = (names: string[]) => names.filter((name) => store.asset(name) !== undefined);
  // One of the two that name it comes to name another, over and over: the first file stays for the other.
  const names = Array.from({ length: 200 }, (_, nth) => `f${nth}`);
  for (const [nth, name] of names.entries()) if (nth > 0) home.says("canvas.changes", batch(4 + nth, [image("pic", name, 4 + nth)], [], [photo(name, "2", 20)]));
  assert.deepEqual([known(names), store.assets().map(({ asset }) => asset)], [["f0", "f199"], ["f0", "f199"]]);
  home.says("canvas.changes", batch(300, [box(undefined, 300)]));
  assert.deepEqual([known(names), store.assets().length], [["f199"], 1]);
  home.says("canvas.changes", batch(301, [], [{ node: "pic", at: 301 }]));
  assert.deepEqual([known(names), store.assets()], [[], []]);
});

test("two choices that say the same stay apart by their place when another question of the form changes", async () => {
  const fields = (label: string): FormField[] => [{ key: "seat", label: "Seat", asks: "many", choices: ["Window", "Window", "Aisle"] }, { key: "note", label, asks: "words" }];
  const { home, store } = opened({ "canvas.read": page(4, [form("face-1", fields("Note"))]) });
  await settle();
  store.fill("signup", seen(store, "signup"), "seat", { picked: [1, 2] });
  // Another question is worded anew: the second window is still the second window, and nothing that was picked is lost.
  home.says("canvas.changes", batch(5, [form("face-2", fields("Anything else"), { changed: 5 })]));
  assert.deepEqual([store.draft("signup")?.values.get("seat"), store.draft("signup")?.unsent], [{ picked: [1, 2] }, []]);
});

test("a question keyed by a name every object has is a question like any other: blank it is still needed, and what was cleared is not sent", async () => {
  const fields: FormField[] = [{ key: "constructor", label: "Builder", asks: "words", needed: true }, { key: "__proto__", label: "Kind", asks: "words" }, { key: "words", label: "Notes", asks: "words" }];
  const { home, store } = opened({ "canvas.read": page(4, [form(fixtureDigest(1), fields)]), "canvas.act": { acted: { revision: 5, told: true } } });
  await settle();
  assert.equal(await store.send("signup", seen(store, "signup")), "refused");
  assert.deepEqual([store.draft("signup")?.trouble, home.asked("canvas.act")], ["Still needed: Builder.", []]);

  store.fill("signup", seen(store, "signup"), "__proto__", { words: "typed, then taken back" });
  // What stands under one question is no answer to another, and gives the draft nothing it did not have.
  assert.deepEqual([store.draft("signup")?.values.get("words"), store.draft("signup")?.values.get("__proto__")], [undefined, { words: "typed, then taken back" }]);
  store.fill("signup", seen(store, "signup"), "__proto__", undefined);
  store.fill("signup", seen(store, "signup"), "constructor", { words: "Ana" });
  assert.equal(await store.send("signup", seen(store, "signup")), "acted");
  assert.deepEqual(home.asked("canvas.act")[0]?.did, { sent: [{ key: "constructor", value: { words: "Ana" } }] });
});

const applied = (revision: number, replaced: object[] = []) => ({ applied: { revision, replaced, more: 0 } });
/** What somebody did, as every screen is told of it. */
const did = (revision: number, person: string, nodes: NodeView[], through: "hand" | "aqua" = "hand", gone: { node: string; at: number }[] = []) => ({ batch: { ...batch(revision, nodes, gone).batch, by: { person, through } } });
/** What was asked to be written, each as the first operation of its batch. */
const wrote = (home: FakeHome) => home.asked("canvas.apply").map(({ ops }) => ops[0]);

test("what goes with something that is removed is not named beside it, however far off it holds on, and what is locked stays", async () => {
  const at = { rect: { x: 0, y: 0, w: 10, h: 10 } };
  const nodes = [
    view("box", { box: { title: "Box" } }, at),
    view("inner", { note: { text: "inner" } }, { ...at, inside: "box" }),
    view("line", { connector: { from: { node: "inner" }, to: { node: "other" } } }),
    view("about", { annotation: { text: "why", about: { node: "line" } } }, at),
    view("looks", { inspector: { of: "about" } }, at),
    view("other", { note: { text: "other" } }, at),
    view("alone", { note: { text: "alone" } }, at),
    view("fixed", { note: { text: "fixed" } }, { ...at, locked: true }),
  ];
  const cases: [picked: string[], named: string[]][] = [
    // The line between them is not picked out, and takes what is about it along all the same.
    [["other", "about"], ["other"]],
    [["looks", "other"], ["other"]],
    [["box", "looks"], ["box"]],
    [["looks", "about", "line", "inner", "box", "other", "alone", "fixed"], ["box", "other", "alone"]],
    // What is held is not taken by what holds on to it.
    [["about", "alone"], ["about", "alone"]],
  ];
  for (const [picked, named] of cases) {
    const { home, store, notices } = opened({ "canvas.read": page(4, nodes), "canvas.apply": applied(5) });
    await settle();
    store.remove(picked);
    await settle();
    assert.deepEqual([home.asked("canvas.apply").map(({ ops }) => ops), notices], [[named.map((node) => ({ remove: node }))], []], `${picked}`);
  }
  // Two that hold on to one another go by either.
  const ring = opened({ "canvas.read": page(4, [view("a", { inspector: { of: "b" } }, at), view("b", { inspector: { of: "a" } }, at)]), "canvas.apply": applied(5) });
  await settle();
  ring.store.remove(["a", "b"]);
  await settle();
  assert.deepEqual(wrote(ring.home), [{ remove: "a" }]);
  const { home, store, notices } = opened({ "canvas.read": page(4, nodes) });
  await settle();
  store.remove(["fixed"]);
  await settle();
  assert.deepEqual([home.asked("canvas.apply"), notices], [[], [{ node: "fixed", says: "It is locked, and wasn’t removed." }]]);
});

test("Undo takes back what its person and their Aqua did, the last first and each once, and never what somebody else did or a press", async () => {
  let revision = 10;
  const { home, store } = opened({ "canvas.read": page(4, [note("a", "a")]), "canvas.apply": () => applied(++revision) });
  await settle();
  assert.equal(store.undoes, false);
  home.says("canvas.changes", did(5, "per_me", [note("b", "b", 5)], "aqua"));
  home.says("canvas.changes", did(6, "per_ana", [note("c", "c", 6)]));
  home.says("canvas.changes", did(7, "per_me", [form("f1", FIELDS, { changed: 7, acted: { last: 7, people: 1 } })]));
  store.write([{ set: { node: "a", name: "A" } }]);
  await settle();
  // The same change is told on the stream too, and is one doing.
  home.says("canvas.changes", did(11, "per_me", [note("a", "a", 11)]));
  home.says("canvas.changes", did(9, "per_me", [], "hand", [{ node: "b", at: 9 }]));
  for (const nth of [0, 1, 2]) {
    assert.equal(store.undoes, true);
    store.undo();
    // Another press while one is on its way asks nothing more.
    assert.equal(store.undoes, false);
    store.undo();
    // What takes it back is told of before its answer, or after it, and is nothing to take back.
    if (nth === 1) home.says("canvas.changes", did(revision, "per_me", [note("b", "b", revision)]));
    await settle();
    if (nth !== 1) home.says("canvas.changes", did(revision, "per_me", [note("a", "a", revision)]));
  }
  assert.deepEqual([wrote(home).slice(1), store.undoes], [[{ undo: 11 }, { undo: 9 }, { undo: 5 }], false]);
  assert.ok(home.asked("canvas.apply").every(({ ops }) => ops.length === 1));
  store.undo();
  await settle();
  assert.equal(wrote(home).length, 4);
});

test("an undo goes alone and after what is on its way, and takes that back", async () => {
  const answers = [later<unknown>(), later<unknown>(), later<unknown>()];
  let nth = 0;
  const { home, store } = opened({ "canvas.read": page(4, [note("a", "a"), note("b", "b")]), "canvas.apply": () => answers[nth++]?.promise });
  await settle();
  home.says("canvas.changes", did(5, "per_me", [note("b", "b", 5)]));
  store.write([{ set: { node: "a", name: "A" } }]);
  store.undo();
  await settle();
  assert.deepEqual(wrote(home), [{ set: { node: "a", name: "A" } }]);
  answers[0]?.resolve(applied(6));
  await settle();
  assert.deepEqual(wrote(home)[1], { undo: 6 });
  // What is done meanwhile waits for it.
  store.write([{ set: { node: "b", name: "B" } }]);
  await settle();
  assert.equal(wrote(home).length, 2);
  answers[1]?.resolve(applied(7));
  await settle();
  assert.deepEqual([wrote(home)[2], store.undoes], [{ set: { node: "b", name: "B" } }, true]);
});

test("what could not be taken back is said, and only what may still be is asked for again", async () => {
  const newer = { node: "a", what: "text", by: { person: "per_ana", through: "hand" }, at: 9 };
  const cases: [answer: unknown, says: string | undefined, again: boolean][] = [
    [applied(8), undefined, false],
    [applied(8, [newer]), "Some of that wasn’t undone: it was changed or used since.", false],
    [{ changed: { revision: 8, newer: [newer], more: 0 } }, "That wasn’t undone: it was changed or used since.", false],
    [refusal("history_gone", "That is too long ago to be undone."), "That is too long ago to be undone.", false],
    [refusal("too_many", "Wait a little."), "Wait a little.", true],
    [new Error("no answer"), "That couldn’t be undone.", true],
  ];
  for (const [answer, says, again] of cases) {
    const { home, store, notices } = opened({ "canvas.read": page(4, [note("a", "a")]), "canvas.apply": () => answer });
    await settle();
    home.says("canvas.changes", did(5, "per_me", [note("a", "a", 5)]));
    store.undo();
    await settle();
    assert.deepEqual([notices.map((notice) => notice.says), store.undoes], [says === undefined ? [] : [says], again], says);
  }
  // Out of reach nothing is asked, and it is there once the home is.
  const { home, store, notices } = opened({ "canvas.read": page(4, [note("a", "a")]), "canvas.apply": applied(8) });
  await settle();
  home.says("canvas.changes", did(5, "per_me", [note("a", "a", 5)]));
  store.reach(false, false);
  store.undo();
  await settle();
  assert.deepEqual([wrote(home), notices.map(({ says }) => says), store.undoes], [[], ["This CYFR can’t be reached. Nothing was changed."], true]);
});
