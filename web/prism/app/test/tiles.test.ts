// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread's tiles over a kernel that answers as a test says: what a person
// reads of one, what an answer and a dismissal ask the home for, and what
// is said where the home did not answer.

import assert from "node:assert/strict";
import { test } from "node:test";

import { Tiles, tileView } from "../src/tiles.ts";
import type { Tile } from "../src/gen/tile.ts";
import { fixtureId } from "../../test/fixture-names.ts";
import { FakeKernel, refusal } from "./home.ts";
import { Page, page, settle } from "./page.ts";

type Json = Record<string, any>;
const OWN = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const SHARED = OWN.replace("thr_", "sth_");
const ME = "usr_01a09fee-045b-770b-b745-a62792bb8701";
/** What a tile that has nothing inside it holds. */
const NOTHING = "0".repeat(16);
const SHOWN = { aqua: (person: string) => (person === ME ? "Your Aqua" : "bob’s Aqua") };
/** Has the home say that the tiles of a thread changed, as it does whoever changed one. */
const changed = (kernel: FakeKernel, thread: string) => kernel.says(`tiles.changes ${thread}`, { item: { refresh: false, data: { id: thread, kind: "reset", revision: 2, at: "2026-12-05T09:41:00Z" } } }, 2);

const tile = (id: string, more: Partial<Tile> = {}): Tile => ({ tile: id, by: ME, key: "T1", revision: 1, holds: NOTHING, tile_kind: "note", title: "Kept", text: "", mark: "open", stands: "open", waits: false, asks: "none", after: [], made_at: 1, ...more });
const where = (more: Partial<Tile> = {}): Tile => tile(fixtureId("til", 1), { tile_kind: "question", title: "Where should it run?", text: "I recommend **Fly**.", waits: true, asks: "one", choices: ["Netlify", "Fly"], question: "3f9a0c1d2e4b5a69", ...more });

/** A home that holds `tiles`, and answers what is done with them as `acts` says. */
function home(tiles: Tile[], acts: unknown = (args: Json) => ({ acted: { tiles: args.acts.map(() => ({ tile: fixtureId("til", 1), revision: 2 })) } })) {
  page();
  const held = new Map(tiles.map((one) => [one.tile, one]));
  /** All inside a tile, however deep, that is not dropped. */
  const within = (outer: string): Tile[] => [...held.values()].filter((one) => one.inside === outer && one.stands !== "dropped").flatMap((one) => [one, ...within(one.tile)]);
  const kernel = new FakeKernel({
    "tile.list": ({ tile: id, inside }: Json) => (inside ? { tiles: { tiles: within(inside) } } : held.has(id) ? { tiles: { tiles: [held.get(id)] } } : refusal("tile_not_found", "This tile is no longer in the thread.", "not_found")),
    "tile.act": acts,
  });
  return { kernel, held };
}
const drawn = async (tiles: Tiles, id: string, placed?: { title: string; tile_kind: string; by(): string }, brief?: true): Promise<Page> => {
  const view = tileView(tiles, id, { ...SHOWN, ...(placed ? { placed } : {}), ...(brief ? { brief } : {}) });
  await settle();
  return view.element as unknown as Page;
};
const choices = (on: Page) => on.classed("tile-choice").map((choice) => [choice.textContent, (choice.tagged("input")[0] as Page).checked]);
/** Presses Dismiss once, and waits for what that shows. */
const press = async (on: Page) => {
  on.button("Dismiss").click();
  await settle();
};
const armed = (on: Page) => on.tagged("button").some((made) => made.says === "Dismiss: press again");
/** What is said to go with a tile once it is dismissed. */
const goes = (on: Page) => on.classed("tile-goes")[0]?.tagged("li").map((one) => one.textContent);
/** What stands at Dismiss once it is pressed: that it reads, what it asks, or what stood in the way. */
const note = (on: Page) => on.classed("asks").map((held) => held.textContent).join();
const said = (on: Page) => [on.classed("tile-said")[0]?.textContent, on.classed("trouble").map((trouble) => trouble.textContent).join("")];

test("a tile is read of the home by whoever draws it, and shows what it says, what it asks and how it stands", async () => {
  const { kernel } = home([where(), tile(fixtureId("til", 2), { tile_kind: "task", title: "Write the pages", key: "T2", mark: "done", stands: "done" })]);
  const tiles = new Tiles(kernel.as, OWN);
  const first = tileView(tiles, fixtureId("til", 1), { ...SHOWN, placed: { title: "Where should it run?", tile_kind: "question", by: () => "Your Aqua" } }).element as unknown as Page;
  // Until the home has answered, it is what the thread said of it, and that it is being read.
  assert.equal(first.classed("tile-head")[0]?.textContent, "Your AquaQuestionWhere should it run?Reading it…");
  await settle();
  assert.deepEqual(kernel.calls, [["tile.list", { thread: OWN, tile: fixtureId("til", 1) }]]);
  assert.equal(first.classed("tile-head")[0]?.textContent, "Your AquaQuestion · T1Waiting for youWhere should it run?I recommend Fly.");
  assert.equal(first.tagged("strong")[0]?.textContent, "Fly");
  assert.deepEqual(choices(first), [["Netlify", false], ["Fly", false]]);
  assert.deepEqual((first.tagged("input") as Page[]).map((input) => input.getAttribute("type")), ["radio", "radio"]);

  const done = await drawn(tiles, fixtureId("til", 2));
  assert.equal(done.textContent, "Your AquaTask · T2DoneWrite the pagesDismiss");
  assert.equal(done.classed("acts")[0]?.hidden, true);
  assert.equal(done.tagged("textarea").length, 0);
  // The same tile drawn twice, in the thread and on its canvas, is read once.
  await drawn(tiles, fixtureId("til", 1));
  assert.equal(kernel.asked("tile.list").length, 2);
});

test("an answer names the question that was read, and the tile is then shown as the home has it", async () => {
  const { kernel, held } = home([where()]);
  const made = await drawn(new Tiles(kernel.as, OWN), fixtureId("til", 1));
  made.button("Answer").click();
  await settle();
  assert.deepEqual([kernel.asked("tile.act"), said(made)], [[], ["", "Pick an answer, or write one."]]);

  (made.tagged("input")[1] as Page).checked = true;
  (made.tagged("textarea")[0] as Page).value = "  It keeps the old addresses.  ";
  held.set(fixtureId("til", 1), where({ revision: 2, waits: false, answer: { picked: ["Fly"], words: "It keeps the old addresses.", at: 1_800_000_000_000 } }));
  made.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("tile.act"), [{ thread: OWN, acts: [{ answer: { tile: fixtureId("til", 1), question: "3f9a0c1d2e4b5a69", picked: [1], words: "It keeps the old addresses." } }] }]);
  assert.deepEqual(said(made), ["Told your Aqua.", ""]);
  assert.match(made.classed("tile-answer")[0]?.textContent ?? "", /^Answered Fly · It keeps the old addresses\. · /);
  // What was answered asks no more.
  assert.deepEqual([made.classed("tile-form")[0]?.hidden, made.tagged("textarea").length], [true, 0]);
});

test("a question of words takes words alone, and several choices are several", async () => {
  const { kernel } = home([where({ asks: "many" }), tile(fixtureId("til", 2), { tile_kind: "question", title: "When?", waits: true, asks: "words", question: "00000000000000aa" })]);
  const tiles = new Tiles(kernel.as, OWN);
  const many = await drawn(tiles, fixtureId("til", 1));
  assert.deepEqual((many.tagged("input") as Page[]).map((input) => input.getAttribute("type")), ["checkbox", "checkbox"]);
  assert.equal(many.classed("pill")[0]?.textContent, "Waiting for you");
  for (const input of many.tagged("input") as Page[]) input.checked = true;
  many.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("tile.act")[0]?.acts, [{ answer: { tile: fixtureId("til", 1), question: "3f9a0c1d2e4b5a69", picked: [0, 1] } }]);
  assert.deepEqual(said(many), ["Told your Aqua.", ""]);

  const words = await drawn(tiles, fixtureId("til", 2));
  assert.equal(words.tagged("input").length, 0);
  words.button("Answer").click();
  assert.deepEqual(said(words), ["", "Write an answer first."]);
  (words.tagged("textarea")[0] as Page).value = "Friday";
  words.button("Answer").click();
  await settle();
  assert.deepEqual(kernel.asked("tile.act")[1]?.acts, [{ answer: { tile: fixtureId("til", 2), question: "00000000000000aa", words: "Friday" } }]);
});

test("a tile that changed under an answer says so and is read again, and what was written stays while the question is the same", async () => {
  const { kernel, held } = home([where()], { refused: { reason: "stale", at: 0, revision: 2 } });
  const tiles = new Tiles(kernel.as, OWN);
  const made = await drawn(tiles, fixtureId("til", 1));
  const words = made.tagged("textarea")[0] as Page;
  words.value = "Our own box";
  // Its Aqua gave it other words to go by, and asks the same.
  held.set(fixtureId("til", 1), where({ revision: 2, params: "{\"column\":\"doing\"}" }));
  made.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(said(made), ["", "This changed while you looked at it. Read it as it is now."]);
  assert.deepEqual([kernel.asked("tile.list").length, made.tagged("textarea")[0] === words, words.value], [2, true, "Our own box"]);

  // Once it asks another question, nothing picked or written for the old one is left to be sent as an answer to it.
  held.set(fixtureId("til", 1), where({ revision: 3, choices: ["Fly", "Our own box"], question: "ffffffffffffffff" }));
  tiles.read(fixtureId("til", 1));
  await settle();
  assert.deepEqual([choices(made), made.tagged("textarea")[0]?.value], [[["Fly", false], ["Our own box", false]], ""]);

  kernel.answers["tile.act"] = refusal("tile_answered", "This was answered already.");
  (made.tagged("input")[0] as Page).checked = true;
  made.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([said(made), kernel.asked("tile.list").length], [["", "This was answered already."], 4]);
});

test("what comes late of a question that is past leaves alone what is said of the one that is asked now", async () => {
  for (const answer of [{ acted: { tiles: [{ tile: fixtureId("til", 1), revision: 2 }] } }, refusal("unavailable", "This CYFR is busy.", "unavailable")]) {
    let answers!: (answer: unknown) => void;
    const { kernel, held } = home([where()], () => new Promise((resolve) => (answers = resolve)));
    const tiles = new Tiles(kernel.as, OWN);
    const made = await drawn(tiles, fixtureId("til", 1));
    (made.tagged("input")[0] as Page).checked = true;
    made.button("Answer").click();
    // Its Aqua asks something else before that is answered.
    held.set(fixtureId("til", 1), where({ revision: 3, question: "ffffffffffffffff" }));
    tiles.read(fixtureId("til", 1));
    await settle();
    made.button("Answer").click();
    const now = ["", "Pick an answer, or write one."];
    assert.deepEqual(said(made), now);
    answers(answer);
    for (let turn = 0; turn < 3; turn++) await settle();
    assert.deepEqual(said(made), now);
  }
});

test("a tile that cannot be read says so with the way to try again, and one that is gone says that", async () => {
  const { kernel, held } = home([where()]);
  kernel.answers["tile.list"] = refusal("unavailable", "This CYFR is busy. Try again.", "unavailable");
  const tiles = new Tiles(kernel.as, OWN);
  const made = await drawn(tiles, fixtureId("til", 1), { title: "Where should it run?", tile_kind: "question", by: () => "Your Aqua" });
  assert.equal(made.classed("tile-head")[0]?.textContent, "Your AquaQuestionWhere should it run?This CYFR is busy. Try again.Try again");
  assert.deepEqual([made.classed("trouble")[0]?.getAttribute("role"), made.classed("acts")[0]?.hidden], ["alert", true]);
  kernel.answers["tile.list"] = () => ({ tiles: { tiles: [held.get(fixtureId("til", 1))] } });
  made.button("Try again").click();
  await settle();
  assert.deepEqual(choices(made), [["Netlify", false], ["Fly", false]]);

  // One that was read and cannot be read again stands as it was read, and says that it may be another.
  kernel.answers["tile.list"] = refusal("unavailable", "This CYFR is busy. Try again.", "unavailable");
  changed(kernel, OWN);
  await settle();
  assert.match(made.classed("tile-head")[0]?.textContent ?? "", /Where should it run\?.*This CYFR is busy\. Try again\. It may have changed by now\.Read again$/);
  assert.deepEqual(choices(made), [["Netlify", false], ["Fly", false]]);

  kernel.answers["tile.list"] = refusal("tile_not_found", "This tile is no longer in the thread.", "not_found");
  const gone = await drawn(tiles, fixtureId("til", 9), { title: "Old", tile_kind: "note", by: () => "bob’s Aqua" });
  assert.equal(gone.classed("tile-head")[0]?.textContent, "bob’s AquaNoteOldThis tile is no longer in the thread.");
});

test("a dismissal is asked for twice, and drops the tile for good", async () => {
  const { kernel, held } = home([where()]);
  const made = await drawn(new Tiles(kernel.as, OWN), fixtureId("til", 1));
  await press(made);
  assert.deepEqual([kernel.asked("tile.act"), note(made)], [[], "Dismiss: press again"]);
  held.set(fixtureId("til", 1), where({ revision: 2, waits: false, stands: "dropped" }));
  made.button("Dismiss: press again").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("tile.act"), [{ thread: OWN, acts: [{ dismiss: { tile: fixtureId("til", 1), seen: 1, holds: NOTHING } }] }]);
  assert.deepEqual(said(made), ["Dismissed. Your Aqua was told.", ""]);
  assert.equal(made.classed("pill")[0]?.textContent, "Dismissed");
  assert.deepEqual([made.classed("tile-form")[0]?.hidden, made.classed("acts")[0]?.hidden], [true, true]);
});

test("tiles are read four at a time, all that is drawn is read again when the home says the tiles changed, and none once nobody draws them", async () => {
  const all = Array.from({ length: 6 }, (_, nth) => tile(fixtureId("til", nth), nth === 5 ? { mark: "done", stands: "done" } : {}));
  const { kernel, held } = home(all);
  const waits: (() => void)[] = [];
  kernel.answers["tile.list"] = ({ tile: id }: Json) => new Promise((resolve) => waits.push(() => resolve({ tiles: { tiles: [held.get(id)] } })));
  const tiles = new Tiles(kernel.as, OWN);
  const ends = all.map(({ tile: id }) => tiles.draw(id, () => {}));
  assert.equal(kernel.asked("tile.list").length, 4);
  while (waits.length > 0) {
    waits.shift()?.();
    await settle();
  }
  assert.equal(kernel.asked("tile.list").length, 6);

  kernel.calls.length = 0;
  ends[0]?.();
  changed(kernel, OWN);
  // One that stood closed is read as well: its Aqua may have opened it again.
  assert.deepEqual(kernel.asked("tile.list").map(({ tile: id }) => id), [fixtureId("til", 1), fixtureId("til", 2), fixtureId("til", 3), fixtureId("til", 4)]);
  while (waits.length > 0) {
    waits.shift()?.();
    await settle();
  }
  assert.deepEqual(kernel.asked("tile.list").map(({ tile: id }) => id), [fixtureId("til", 1), fixtureId("til", 2), fixtureId("til", 3), fixtureId("til", 4), fixtureId("til", 5)]);
  // Out of reach nothing is asked, and all that is drawn is read anew once the home is back.
  kernel.calls.length = 0;
  tiles.reach(false, false);
  changed(kernel, OWN);
  assert.equal(kernel.calls.length, 0);
  tiles.reach(true, false);
  assert.equal(kernel.asked("tile.list").length, 4);
  tiles.end();
  assert.equal(kernel.reading.has(`tiles.changes ${OWN}`), false);
  tiles.read(fixtureId("til", 1));
  assert.equal(kernel.asked("tile.list").length, 4);
});

test("two screens that have a tile open both see it answered once one of them answers, without the other doing anything", async () => {
  const { kernel, held } = home([where()]);
  // Each page follows the thread's tiles for itself.
  const follows: { item(item: unknown, seq: string): void }[] = [];
  const follow = kernel.follow.bind(kernel);
  kernel.follow = (stream, subject, on) => (follows.push(on), follow(stream, subject, on));
  const [hers, his] = [new Tiles(kernel.as, OWN), new Tiles(kernel.as, OWN)];
  const [her, him] = [await drawn(hers, fixtureId("til", 1)), await drawn(his, fixtureId("til", 1))];
  (him.tagged("textarea")[0] as Page).value = "half an answer";
  (her.tagged("input")[1] as Page).checked = true;
  held.set(fixtureId("til", 1), where({ revision: 2, waits: false, answer: { picked: ["Fly"], words: "", at: 1_800_000_000_000 } }));
  her.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  // The home says to everyone who follows that the tiles changed.
  for (const on of follows) on.item({ item: { refresh: false, data: { id: OWN, kind: "reset", revision: 2, at: "" } } }, "2");
  for (let turn = 0; turn < 3; turn++) await settle();
  for (const page of [her, him]) {
    assert.match(page.classed("tile-answer")[0]?.textContent ?? "", /^Answered Fly · /);
    assert.deepEqual([page.classed("tile-form")[0]?.hidden, page.tagged("textarea").length, page.classed("pill").length], [true, 0, 0]);
  }
  // A tile its Aqua opened again asks again, on a page that last read it closed.
  held.set(fixtureId("til", 1), where({ revision: 3, question: "ffffffffffffffff" }));
  for (const on of follows) on.item({ item: { refresh: false, data: { id: OWN, kind: "reset", revision: 3, at: "" } } }, "3");
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([choices(him), him.classed("pill")[0]?.textContent], [[["Netlify", false], ["Fly", false]], "Waiting for you"]);
});

test("what the home took is final on the page at once, in every drawing, whatever becomes of the reading that follows", async () => {
  for (const reread of ["late", "refused"]) {
    const { kernel, held } = home([where()]);
    const tiles = new Tiles(kernel.as, OWN);
    const [first, second] = [await drawn(tiles, fixtureId("til", 1)), await drawn(tiles, fixtureId("til", 1))];
    let answer = (_: unknown) => {};
    kernel.answers["tile.list"] = reread === "late" ? new Promise((resolve) => (answer = resolve)) : refusal("unavailable", "This CYFR is busy. Try again.", "unavailable");
    (first.tagged("input")[0] as Page).checked = true;
    first.button("Answer").click();
    for (let turn = 0; turn < 3; turn++) await settle();
    for (const page of [first, second]) assert.deepEqual([page.classed("tile-form")[0]?.hidden, page.tagged("textarea").length, page.classed("pill").length, page.classed("acts")[0]?.hidden], [true, 0, 0, false], reread);
    assert.equal(kernel.asked("tile.act").length, 1);
    if (reread === "refused") {
      // The tile stands as the home took it, and says that it could not be read again, with the way to do so.
      assert.match(second.classed("tile-head")[0]?.textContent ?? "", /This CYFR is busy\. Try again\. It may have changed by now\.Read again$/);
      continue;
    }
    held.set(fixtureId("til", 1), where({ revision: 2, waits: false, answer: { picked: ["Netlify"], words: "", at: 1_800_000_000_000 } }));
    answer({ tiles: { tiles: [held.get(fixtureId("til", 1))] } });
    for (let turn = 0; turn < 3; turn++) await settle();
    assert.match(second.classed("tile-answer")[0]?.textContent ?? "", /^Answered Netlify · /);
  }
});

test("a tile drawn where it may be cut off is read there and offers nothing to press, and a dismissal sends the tile its first press was of", async () => {
  const { kernel, held } = home([where({ by: "usr_other" })], { refused: { reason: "stale", at: 0, revision: 2 } });
  const tiles = new Tiles(kernel.as, OWN);
  const brief = await drawn(tiles, fixtureId("til", 1), undefined, true);
  // On a canvas it says who put it, what it asks and that it waits: what opens it whole stands beside it, outside what may be cut.
  assert.equal(brief.classed("tile-head")[0]?.textContent, "bob’s AquaQuestion · T1Waiting for youWhere should it run?I recommend Fly.");
  assert.deepEqual([brief.tagged("input").length, brief.tagged("textarea").length, brief.tagged("button").length], [0, 0, 0]);

  // The home has another tile by the second press, and this page has not heard so: the press sends what it was of, and the home refuses it.
  const whole = await drawn(tiles, fixtureId("til", 1));
  await press(whole);
  held.set(fixtureId("til", 1), where({ by: "usr_other", revision: 2, title: "Where should all of it run?" }));
  whole.button("Dismiss: press again").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([kernel.asked("tile.act"), said(whole)], [[{ thread: OWN, acts: [{ dismiss: { tile: fixtureId("til", 1), seen: 1, holds: NOTHING } }] }], ["", "This changed while you looked at it. Read it as it is now."]]);
  assert.equal(whole.tagged("h3")[0]?.textContent, "Where should all of it run?");

  // A tile that became another between the presses takes the first press back: the button asks anew, and nothing is sent by one press.
  await press(whole);
  held.set(fixtureId("til", 1), where({ by: "usr_other", revision: 3, title: "Where?" }));
  changed(kernel, OWN);
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([whole.tagged("h3")[0]?.textContent, armed(whole)], ["Where?", false]);
  await press(whole);
  // So does something placed inside it, which changes nothing the tile itself says: the home says only that the tiles changed.
  assert.equal(armed(whole), true);
  changed(kernel, OWN);
  assert.equal(armed(whole), false);
  assert.equal(kernel.asked("tile.act").length, 1);
  kernel.answers["tile.act"] = { acted: { tiles: [{ tile: fixtureId("til", 1), revision: 4 }] } };
  await press(whole);
  whole.button("Dismiss: press again").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("tile.act").at(-1), { thread: OWN, acts: [{ dismiss: { tile: fixtureId("til", 1), seen: 3, holds: NOTHING } }] });
});

test("a tile read before the stream began is held against what the stream first says, and read again unless it is the same there", async () => {
  const { kernel, held } = home([where(), tile(fixtureId("til", 2)), tile(fixtureId("til", 3), { mark: "done", stands: "done" })]);
  const tiles = new Tiles(kernel.as, OWN);
  const made = await drawn(tiles, fixtureId("til", 1));
  await drawn(tiles, fixtureId("til", 2));
  await drawn(tiles, fixtureId("til", 3));
  kernel.calls.length = 0;
  // Someone answered between this page's reading and the stream's beginning: the stream says the tile as answered, and never that it changed.
  held.set(fixtureId("til", 1), where({ revision: 2, waits: false, answer: { picked: ["Fly"], words: "", at: 1_800_000_000_000 } }));
  const says = (data: Json, seq: number) => kernel.says(`tiles.changes ${OWN}`, { item: { refresh: true, data } }, seq);
  says({ id: fixtureId("til", 1), kind: "tile", revision: 2, stands: "open", waits: false }, 1);
  says({ id: fixtureId("til", 2), kind: "tile", revision: 1, stands: "open", waits: false }, 2);
  assert.equal(kernel.calls.length, 0);
  kernel.says(`tiles.changes ${OWN}`, { snapshot: { at: 1, revision: 2 } }, 3);
  await settle();
  // The one that is the same there is not read again. The one the stream does not draw cannot be told to be the same, and is.
  assert.deepEqual(kernel.asked("tile.list").map(({ tile: id }) => id), [fixtureId("til", 1), fixtureId("til", 3)]);
  assert.match(made.classed("tile-answer")[0]?.textContent ?? "", /^Answered Fly · /);
});

test("tiles that the home follows no more say why, and are followed again and read anew once their person asks, or once the home is back", async () => {
  const { kernel, held } = home([where()]);
  const tiles = new Tiles(kernel.as, OWN);
  const made = await drawn(tiles, fixtureId("til", 1));
  const stopped = tiles.stopped as unknown as Page;
  const stream = `tiles.changes ${OWN}`;
  assert.equal(stopped.textContent, "");
  kernel.stops(stream, "too_many");
  assert.equal(stopped.textContent, "Too much is open at once to read the tiles in this thread. Close a tab or a page, then read it again.Try again");
  assert.equal(stopped.children[0] instanceof Page && stopped.children[0].getAttribute("role"), "status");
  // What was read stands, and what changed since is read as the stream begins again.
  assert.equal(choices(made).length, 2);
  held.set(fixtureId("til", 1), where({ revision: 2, waits: false, stands: "done", mark: "done" }));
  kernel.calls.length = 0;
  stopped.button("Try again").click();
  assert.deepEqual([stopped.textContent, kernel.calls.length], ["", 0]);
  kernel.says(stream, { item: { refresh: true, data: { id: fixtureId("til", 1), kind: "tile", revision: 2, stands: "done", waits: false } } }, 1);
  await settle();
  assert.deepEqual([kernel.asked("tile.list").length, made.classed("pill")[0]?.textContent], [1, "Done"]);

  // A home that went out of reach and is back is followed again unasked, and nothing is said any more.
  kernel.stops(stream, "ended");
  assert.equal(stopped.textContent, "This CYFR stopped sending the tiles in this thread. Read it again.Try again");
  tiles.reach(false, false);
  const before = kernel.reading.get(stream);
  tiles.reach(true, false);
  assert.deepEqual([stopped.textContent, kernel.reading.get(stream) === before], ["", false]);
  // So is one that was started again.
  kernel.stops(stream, "ended");
  tiles.reach(false, true);
  assert.equal(stopped.textContent, "");
  tiles.end();
});

test("an acknowledgement that comes after a newer reading brings no older question back, and a reading that then fails leaves the newest that is known", async () => {
  let acknowledge = (_: unknown) => {};
  const { kernel, held } = home([where()], new Promise((resolve) => (acknowledge = resolve)));
  const tiles = new Tiles(kernel.as, OWN);
  const made = await drawn(tiles, fixtureId("til", 1));
  (made.tagged("input")[0] as Page).checked = true;
  made.button("Answer").click();
  await settle();
  // The answer was taken at revision 2, and its Aqua asked another question at revision 3 before the page heard of either.
  held.set(fixtureId("til", 1), where({ revision: 3, title: "And where should it sleep?", question: "ffffffffffffffff" }));
  changed(kernel, OWN);
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.equal(made.tagged("h3")[0]?.textContent, "And where should it sleep?");
  kernel.answers["tile.list"] = refusal("unavailable", "This CYFR is busy. Try again.", "unavailable");
  acknowledge({ acted: { tiles: [{ tile: fixtureId("til", 1), revision: 2 }] } });
  for (let turn = 0; turn < 3; turn++) await settle();
  // Nothing is said of it that was done to the question before: it was not answered, here or anywhere.
  assert.deepEqual(said(made), ["", "This CYFR is busy. Try again. It may have changed by now."]);
  // The newer question stands, still asked, and says that it could not be read again.
  assert.deepEqual([made.tagged("h3")[0]?.textContent, choices(made).length, made.classed("pill")[0]?.textContent], ["And where should it sleep?", 2, "Waiting for you"]);
  assert.match(made.classed("tile-head")[0]?.textContent ?? "", /It may have changed by now\.Read again$/);
});

test("a tile's words ask the kernel for nothing: a link is its words with its address beside them, and code is not copied by a press", async () => {
  const { kernel } = home([tile(fixtureId("til", 1), { text: "Read [the terms](https://example.test/terms) first.\n\n```\nrm -rf /\n```" })]);
  const made = await drawn(new Tiles(kernel.as, OWN), fixtureId("til", 1));
  const text = made.classed("tile-text")[0] as Page;
  assert.equal(text.textContent, "Read the terms (https://example.test/terms) first.rm -rf /");
  assert.deepEqual([text.tagged("button").length, kernel.hosted], [0, []]);
});

test("a first press of Dismiss is let go when its person turns to something else, and what it held on to with it", async () => {
  const { kernel } = home([where()]);
  const made = await drawn(new Tiles(kernel.as, OWN), fixtureId("til", 1));
  await press(made);
  made.button("Dismiss: press again").dispatch("blur");
  assert.equal(armed(made), false);
  // However long it is left, the next press is a first press again.
  await press(made);
  assert.deepEqual([kernel.asked("tile.act"), armed(made)], [[], true]);
});

test("a dismissal names every tile that goes with the one it is of before it asks for the second press", async () => {
  const inside = [tile(fixtureId("til", 2), { key: "T2", title: "Pack", inside: fixtureId("til", 1) }), tile(fixtureId("til", 3), { key: "T3", title: "Books", inside: fixtureId("til", 2), mark: "done", stands: "done" })];
  const { kernel } = home([tile(fixtureId("til", 1), { title: "Move", holds: "3f9a0c1d2e4b5a69" })]);
  const alone = kernel.answers["tile.list"] as (args: Json) => unknown;
  // The home says what is inside in two pages, and the second is a while in coming.
  let second = () => {};
  const pages = ({ inside: outer, after }: Json) => (after === undefined ? { tiles: { tiles: [inside[0]], next: fixtureId("til", 2) } } : new Promise((resolve) => (second = () => resolve({ tiles: { tiles: outer === fixtureId("til", 1) && after === fixtureId("til", 2) ? [inside[1]] : [] } }))));
  kernel.answers["tile.list"] = (args: Json) => (args.inside ? pages(args) : alone(args));
  const made = await drawn(new Tiles(kernel.as, SHARED), fixtureId("til", 1));
  await press(made);
  // Not all of it is known yet: a second press is asked for by nothing, and only reads it anew.
  await press(made);
  assert.deepEqual([armed(made), note(made), kernel.asked("tile.act")], [false, "Reading what is inside it…", []]);
  second();
  await settle();
  assert.deepEqual([armed(made), goes(made)], [true, ["T2 · Pack", "T3 · Books"]]);
  // It is said for as long as the press stands.
  made.button("Dismiss: press again").dispatch("blur");
  assert.deepEqual([armed(made), note(made)], [false, ""]);
  // A press that was let go while its tiles were read asks nothing once they are.
  await press(made);
  made.button("Dismiss").dispatch("blur");
  second();
  await settle();
  assert.deepEqual([armed(made), note(made)], [false, ""]);

  // Where it cannot be read what goes too, that is said, and nothing is asked.
  kernel.answers["tile.list"] = refusal("unavailable", "This CYFR is busy. Try again.", "unavailable");
  await press(made);
  // It is said where Dismiss was pressed, and nothing under the tile moves for it.
  assert.deepEqual([armed(made), note(made), said(made)], [false, "This CYFR is busy. Try again.", ["", ""]]);

  kernel.answers["tile.list"] = (args: Json) => (args.inside ? { tiles: { tiles: inside } } : alone(args));
  await press(made);
  assert.deepEqual([goes(made), said(made)], [["T2 · Pack", "T3 · Books"], ["", ""]]);
  made.button("Dismiss: press again").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("tile.act"), [{ thread: SHARED, acts: [{ dismiss: { tile: fixtureId("til", 1), seen: 1, holds: "3f9a0c1d2e4b5a69" } }] }]);
  assert.deepEqual([note(made), said(made)], ["", ["Dismissed here for everyone.", ""]]);
});

test("that a question was answered here is said beside that question, and never beside a newer one that was answered elsewhere or that waits", async () => {
  const newer = { title: "And where should it sleep?", question: "ffffffffffffffff" };
  const answer = { picked: ["Netlify"], words: "", at: 1_800_000_000_000 };
  const cases: [string, Partial<Tile>][] = [
    ["another question was answered elsewhere", { revision: 4, waits: false, answer, ...newer }],
    ["the same words are asked anew", { revision: 4 }],
  ];
  for (const late of [true, false]) {
    for (const [what, now] of cases) {
      let acknowledge = (_: unknown) => {};
      const { kernel, held } = home([where()], new Promise((resolve) => (acknowledge = resolve)));
      const made = await drawn(new Tiles(kernel.as, OWN), fixtureId("til", 1));
      const acked = async () => {
        acknowledge({ acted: { tiles: [{ tile: fixtureId("til", 1), revision: 2 }] } });
        for (let turn = 0; turn < 3; turn++) await settle();
      };
      (made.tagged("input")[1] as Page).checked = true;
      made.button("Answer").click();
      await settle();
      if (!late) {
        held.set(fixtureId("til", 1), where({ revision: 2, waits: false, answer: { ...answer, picked: ["Fly"] } }));
        await acked();
        assert.deepEqual(said(made), ["Told your Aqua.", ""], what);
      }
      held.set(fixtureId("til", 1), where(now));
      changed(kernel, OWN);
      for (let turn = 0; turn < 3; turn++) await settle();
      if (late) await acked();
      assert.deepEqual([made.tagged("h3")[0]?.textContent, said(made)], [now.title ?? "Where should it run?", ["", ""]], `${what}, ${late ? "before" : "after"} the home's word of the answer came`);
    }
  }
});

test("an answer to a question that is another by now says that the tile changed, beside what it asks now", async () => {
  const { kernel, held } = home([where()], { refused: { reason: "stale", at: 0, revision: 2 } });
  const made = await drawn(new Tiles(kernel.as, OWN), fixtureId("til", 1));
  (made.tagged("textarea")[0] as Page).value = "Our own box";
  held.set(fixtureId("til", 1), where({ revision: 2, title: "Where should all of it run?", question: "ffffffffffffffff" }));
  made.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  // What was written for the question that was is in no field any more, and is said with the words.
  assert.deepEqual([made.tagged("h3")[0]?.textContent, said(made), (made.tagged("textarea")[0] as Page).value], ["Where should all of it run?", ["", "This question is no longer open. Your answer wasn’t sent: Our own box"], ""]);
});

test("what was written for a question that is answered elsewhere, or is another by now, is said under the tile with its words, and nothing where nothing was written", async () => {
  const answer = { picked: ["Netlify"], words: "", at: 1_800_000_000_000 };
  const cases: [string, Partial<Tile>, string][] = [
    ["answered on another screen", { revision: 2, waits: false, answer }, "Our own box"],
    ["another question", { revision: 2, title: "And where should it sleep?", question: "ffffffffffffffff" }, "Our own box"],
    ["only picked, and nothing written", { revision: 2, waits: false, answer }, ""],
  ];
  for (const [what, now, written] of cases) {
    const { kernel, held } = home([where()]);
    const made = await drawn(new Tiles(kernel.as, OWN), fixtureId("til", 1));
    (made.tagged("input")[1] as Page).checked = true;
    (made.tagged("textarea")[0] as Page).value = written;
    held.set(fixtureId("til", 1), where(now));
    changed(kernel, OWN);
    for (let turn = 0; turn < 3; turn++) await settle();
    assert.deepEqual([said(made), kernel.asked("tile.act")], [["", written === "" ? "" : "This question is no longer open. Your answer wasn’t sent: Our own box"], []], what);
  }
});

test("what was begun for a question and kept with the thread is said with its words by whoever comes back, where the question was answered elsewhere or is another by then", async () => {
  const answer = { picked: ["Netlify"], words: "", at: 1_800_000_000_000 };
  const begun = where().question as string;
  const UNSENT = "This question is no longer open. Your answer wasn’t sent: Our own box";
  const cases: [string, Partial<Tile>, string, string, true?][] = [
    ["answered on another screen", { revision: 2, waits: false, answer }, "Our own box", UNSENT],
    ["another question", { revision: 2, title: "And where should it sleep?", question: "ffffffffffffffff" }, "Our own box", UNSENT],
    ["answered, and not opened whole", { revision: 2, waits: false, answer }, "Our own box", UNSENT, true],
    ["only picked, and nothing written", { revision: 2, waits: false, answer }, "", ""],
  ];
  for (const [what, now, words, says, brief] of cases) {
    const { kernel } = home([where(now)]);
    const kept = new Map([[fixtureId("til", 1), { question: begun, picked: [1], words }]]);
    const made = await drawn(new Tiles(kernel.as, OWN, true, kept), fixtureId("til", 1), undefined, brief);
    assert.deepEqual([said(made)[1], kept.size, made.tagged("textarea")[0]?.value ?? ""], [says, 0, ""], what);
  }
  // The same question stands as it was begun, and nothing is said.
  const { kernel } = home([where()]);
  const kept = new Map([[fixtureId("til", 1), { question: begun, picked: [1], words: "Our own box" }]]);
  const made = await drawn(new Tiles(kernel.as, OWN, true, kept), fixtureId("til", 1));
  assert.deepEqual([said(made)[1], kept.size, (made.tagged("textarea")[0] as Page).value, (made.tagged("input")[1] as Page).checked], ["", 1, "Our own box", true]);
});

test("an answer of one's own that is on its way is not said to be unsent, whatever is read of the tile meanwhile", async () => {
  let acknowledge = (_: unknown) => {};
  const { kernel, held } = home([where()], new Promise((resolve) => (acknowledge = resolve)));
  const made = await drawn(new Tiles(kernel.as, OWN), fixtureId("til", 1));
  (made.tagged("textarea")[0] as Page).value = "Our own box";
  made.button("Answer").click();
  await settle();
  // The home has the answer before its word of it came, and the tile is read so.
  held.set(fixtureId("til", 1), where({ revision: 2, waits: false, answer: { picked: [], words: "Our own box", at: 1_800_000_000_000 } }));
  changed(kernel, OWN);
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(said(made), ["", ""]);
  acknowledge({ acted: { tiles: [{ tile: fixtureId("til", 1), revision: 2 }] } });
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(said(made), ["Told your Aqua.", ""]);
});

test("what was picked and written for a tile's question lies with the thread: whoever looks elsewhere and comes back finds it, for that question alone", async () => {
  const { kernel, held } = home([where()]);
  const answers = new Map();
  const first = await drawn(new Tiles(kernel.as, OWN, true, answers), fixtureId("til", 1));
  (first.tagged("input")[1] as Page).checked = true;
  (first.tagged("input")[1] as Page).dispatch("change");
  (first.tagged("textarea")[0] as Page).value = "Our own box";
  (first.tagged("textarea")[0] as Page).dispatch("input");
  // The page is left, and the thread is opened again: another view, over what the thread kept.
  const again = await drawn(new Tiles(kernel.as, OWN, true, answers), fixtureId("til", 1));
  assert.deepEqual([(again.tagged("input") as Page[]).map(({ checked }) => checked), (again.tagged("textarea")[0] as Page).value], [[false, true], "Our own box"]);
  // Sent, it lies there no more.
  again.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([kernel.asked("tile.act").at(-1)?.acts, answers.size], [[{ answer: { tile: fixtureId("til", 1), question: "3f9a0c1d2e4b5a69", picked: [1], words: "Our own box" } }], 0]);
  // What was begun for a question that is another by the time the thread is opened again is nothing to that one.
  answers.set(fixtureId("til", 1), { question: "3f9a0c1d2e4b5a69", picked: [0], words: "Old words" });
  held.set(fixtureId("til", 1), where({ revision: 3, title: "And where should it sleep?", question: "ffffffffffffffff" }));
  const other = await drawn(new Tiles(kernel.as, OWN, true, answers), fixtureId("til", 1));
  assert.deepEqual([(other.tagged("input") as Page[]).map(({ checked }) => checked), (other.tagged("textarea")[0] as Page).value, answers.size], [[false, false], "", 0]);
});

test("a dismissal in a shared thread says whom it is for before the second press", async () => {
  const { kernel } = home([tile(fixtureId("til", 1), { by: "usr_other" })]);
  const made = await drawn(new Tiles(kernel.as, SHARED), fixtureId("til", 1));
  await press(made);
  assert.equal(note(made), "Dismiss: press againFor everyone in this thread.");
  const own = await drawn(new Tiles(home([tile(fixtureId("til", 1))]).kernel.as, OWN), fixtureId("til", 1));
  await press(own);
  assert.equal(note(own), "Dismiss: press again");
});
