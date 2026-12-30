// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread's cards over a kernel that answers as a test says: what a person
// reads of one, what an answer and a dismissal ask the home for, and what
// is said where the home did not answer.

import assert from "node:assert/strict";
import { test } from "node:test";

import { Cards, cardView } from "../src/cards.ts";
import type { Card } from "../src/gen/card.ts";
import { FakeKernel, refusal } from "./home.ts";
import { Page, page, settle } from "./page.ts";

type Json = Record<string, any>;
const OWN = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const SHARED = OWN.replace("thr_", "sth_");
const ASKS = { open() {}, copy() {} };

const card = (id: string, more: Partial<Card> = {}): Card => ({ card: id, key: "C1", revision: 1, card_kind: "note", title: "Kept", text: "", mark: "open", stands: "open", waits: false, asks: "none", after: [], made_at: 1, ...more });
const where = (more: Partial<Card> = {}): Card => card("tcd_1", { card_kind: "question", title: "Where should it run?", text: "I recommend **Fly**.", waits: true, asks: "one", choices: ["Netlify", "Fly"], question: "3f9a0c1d2e4b5a69", ...more });

/** A home that holds `cards`, and answers what is done with them as `acts` says. */
function home(cards: Card[], acts: unknown = (args: Json) => ({ acted: { cards: args.acts.map(() => ({ card: "tcd_1", revision: 2 })) } })) {
  page();
  const held = new Map(cards.map((one) => [one.card, one]));
  const kernel = new FakeKernel({
    "card.list": ({ card: id }: Json) => (held.has(id) ? { cards: { cards: [held.get(id)] } } : refusal("thread_card_not_found", "There is no such card.", "not_found")),
    "card.act": acts,
  });
  return { kernel, held };
}
const drawn = async (cards: Cards, id: string, placed?: { title: string; card_kind: string }): Promise<Page> => {
  const view = cardView(cards, id, ASKS, placed);
  await settle();
  return view.element as unknown as Page;
};
const choices = (on: Page) => on.classed("tc-choice").map((choice) => [choice.textContent, (choice.tagged("input")[0] as Page).checked]);
const said = (on: Page) => [on.classed("tc-said")[0]?.textContent, on.classed("trouble").map((trouble) => trouble.textContent).join("")];

test("a card is read of the home by whoever draws it, and shows what it says, what it asks and how it stands", async () => {
  const { kernel } = home([where(), card("tcd_2", { card_kind: "task", title: "Write the pages", key: "C2", mark: "done", stands: "done" })]);
  const cards = new Cards(kernel.as, OWN);
  const first = cardView(cards, "tcd_1", ASKS, { title: "Where should it run?", card_kind: "question" }).element as unknown as Page;
  // Until the home has answered, it is what the thread said of it, and that it is being read.
  assert.equal(first.textContent, "questionWhere should it run?Reading this card…");
  await settle();
  assert.deepEqual(kernel.calls, [["card.list", { thread: OWN, card: "tcd_1" }]]);
  assert.equal(first.classed("tc-head")[0]?.textContent, "question · C1Waits for youWhere should it run?I recommend Fly.");
  assert.equal(first.tagged("strong")[0]?.textContent, "Fly");
  assert.deepEqual(choices(first), [["Netlify", false], ["Fly", false]]);
  assert.deepEqual((first.tagged("input") as Page[]).map((input) => input.getAttribute("type")), ["radio", "radio"]);

  const done = await drawn(cards, "tcd_2");
  assert.equal(done.textContent, "task · C2DoneWrite the pages");
  assert.deepEqual([done.tagged("textarea").length, done.tagged("button").filter((made) => !made.parentElement?.hidden).length], [0, 0]);
  // The same card drawn twice, in the thread and on its canvas, is read once.
  await drawn(cards, "tcd_1");
  assert.equal(kernel.asked("card.list").length, 2);
});

test("an answer names the question that was read, and the card is then shown as the home has it", async () => {
  const { kernel, held } = home([where()]);
  const made = await drawn(new Cards(kernel.as, OWN), "tcd_1");
  made.button("Answer").click();
  await settle();
  assert.deepEqual([kernel.asked("card.act"), said(made)], [[], ["", "Pick an answer, or write one."]]);

  (made.tagged("input")[1] as Page).checked = true;
  (made.tagged("textarea")[0] as Page).value = "  It keeps the old addresses.  ";
  held.set("tcd_1", where({ revision: 2, waits: false, answer: { picked: ["Fly"], words: "It keeps the old addresses.", at: 1_800_000_000_000 } }));
  made.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("card.act"), [{ thread: OWN, acts: [{ answer: { card: "tcd_1", question: "3f9a0c1d2e4b5a69", picked: [1], words: "It keeps the old addresses." } }] }]);
  assert.deepEqual(said(made), ["Told your Aqua.", ""]);
  assert.match(made.classed("tc-answer")[0]?.textContent ?? "", /^Answered Fly · It keeps the old addresses\. · /);
  // What was answered asks no more.
  assert.deepEqual([made.classed("tc-form")[0]?.hidden, made.tagged("textarea").length], [true, 0]);
});

test("a question of words takes words alone, several choices are several, and in a shared thread nobody's Aqua is said to be told", async () => {
  const { kernel } = home([where({ asks: "many" }), card("tcd_2", { card_kind: "question", title: "When?", waits: true, asks: "words", question: "00000000000000aa" })]);
  const cards = new Cards(kernel.as, SHARED);
  const many = await drawn(cards, "tcd_1");
  assert.deepEqual((many.tagged("input") as Page[]).map((input) => input.getAttribute("type")), ["checkbox", "checkbox"]);
  assert.equal(many.classed("pill")[0]?.textContent, "Waits for an answer");
  for (const input of many.tagged("input") as Page[]) input.checked = true;
  many.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("card.act")[0]?.acts, [{ answer: { card: "tcd_1", question: "3f9a0c1d2e4b5a69", picked: [0, 1] } }]);
  assert.deepEqual(said(many), ["Answered here for everyone. Nobody’s Aqua was started.", ""]);

  const words = await drawn(cards, "tcd_2");
  assert.equal(words.tagged("input").length, 0);
  words.button("Answer").click();
  assert.deepEqual(said(words), ["", "Write an answer first."]);
  (words.tagged("textarea")[0] as Page).value = "Friday";
  words.button("Answer").click();
  await settle();
  assert.deepEqual(kernel.asked("card.act")[1]?.acts, [{ answer: { card: "tcd_2", question: "00000000000000aa", words: "Friday" } }]);
});

test("a card that changed under an answer says so and is read again, and what was written stays while the question is the same", async () => {
  const { kernel, held } = home([where()], { refused: { reason: "stale", at: 0, revision: 2 } });
  const cards = new Cards(kernel.as, OWN);
  const made = await drawn(cards, "tcd_1");
  const words = made.tagged("textarea")[0] as Page;
  words.value = "Our own box";
  // Its Aqua gave it other words to go by, and asks the same.
  held.set("tcd_1", where({ revision: 2, params: "{\"column\":\"doing\"}" }));
  made.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(said(made), ["", "This card changed while you looked at it. Read it as it is now."]);
  assert.deepEqual([kernel.asked("card.list").length, made.tagged("textarea")[0] === words, words.value], [2, true, "Our own box"]);

  // Once it asks another question, nothing picked or written for the old one is left to be sent as an answer to it.
  held.set("tcd_1", where({ revision: 3, choices: ["Fly", "Our own box"], question: "ffffffffffffffff" }));
  cards.read("tcd_1");
  await settle();
  assert.deepEqual([choices(made), made.tagged("textarea")[0]?.value], [[["Fly", false], ["Our own box", false]], ""]);

  kernel.answers["card.act"] = refusal("thread_card_answered", "This was answered already.");
  (made.tagged("input")[0] as Page).checked = true;
  made.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([said(made), kernel.asked("card.list").length], [["", "This was answered already."], 4]);
});

test("a card that cannot be read says so with the way to try again, and one that is gone says that", async () => {
  const { kernel, held } = home([where()]);
  kernel.answers["card.list"] = refusal("unavailable", "Your CYFR is busy. Try again.", "unavailable");
  const cards = new Cards(kernel.as, OWN);
  const made = await drawn(cards, "tcd_1", { title: "Where should it run?", card_kind: "question" });
  assert.equal(made.textContent, "questionWhere should it run?Your CYFR is busy. Try again.Try again");
  assert.equal(made.classed("trouble")[0]?.getAttribute("role"), "alert");
  kernel.answers["card.list"] = () => ({ cards: { cards: [held.get("tcd_1")] } });
  made.button("Try again").click();
  await settle();
  assert.deepEqual(choices(made), [["Netlify", false], ["Fly", false]]);

  // One that was read and cannot be read again stands as it was read, and says that it may be another.
  kernel.answers["card.list"] = refusal("unavailable", "Your CYFR is busy. Try again.", "unavailable");
  cards.openAgain();
  await settle();
  assert.match(made.classed("tc-head")[0]?.textContent ?? "", /Where should it run\?.*Your CYFR is busy\. Try again\. It may be another by now\.Read again$/);
  assert.deepEqual(choices(made), [["Netlify", false], ["Fly", false]]);

  kernel.answers["card.list"] = refusal("thread_card_not_found", "There is no such card.", "not_found");
  const gone = await drawn(cards, "tcd_9", { title: "Old", card_kind: "note" });
  assert.equal(gone.textContent, "noteOldThis card is in this thread no more.");
});

test("a dismissal is asked for twice, and drops the card for good", async () => {
  const { kernel, held } = home([where()]);
  const made = await drawn(new Cards(kernel.as, OWN), "tcd_1");
  made.button("Dismiss").click();
  assert.deepEqual(kernel.asked("card.act"), []);
  held.set("tcd_1", where({ revision: 2, waits: false, stands: "dropped" }));
  made.button("Dismiss: press again").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("card.act"), [{ thread: OWN, acts: [{ dismiss: { card: "tcd_1" } }] }]);
  assert.deepEqual(said(made), ["Dismissed. Your Aqua was told.", ""]);
  assert.equal(made.classed("pill")[0]?.textContent, "Dismissed");
  assert.deepEqual([made.classed("tc-form")[0]?.hidden, made.classed("acts")[0]?.hidden], [true, true]);
});

test("cards are read four at a time, only those that stand open are read again, and none once nobody draws them", async () => {
  const all = Array.from({ length: 6 }, (_, nth) => card(`tcd_${nth}`, nth === 5 ? { mark: "done", stands: "done" } : {}));
  const { kernel, held } = home(all);
  const waits: (() => void)[] = [];
  kernel.answers["card.list"] = ({ card: id }: Json) => new Promise((resolve) => waits.push(() => resolve({ cards: { cards: [held.get(id)] } })));
  const cards = new Cards(kernel.as, OWN);
  const ends = all.map(({ card: id }) => cards.draw(id, () => {}));
  assert.equal(kernel.asked("card.list").length, 4);
  while (waits.length > 0) {
    waits.shift()?.();
    await settle();
  }
  assert.equal(kernel.asked("card.list").length, 6);

  kernel.calls.length = 0;
  ends[0]?.();
  cards.openAgain();
  assert.deepEqual(kernel.asked("card.list").map(({ card: id }) => id), ["tcd_1", "tcd_2", "tcd_3", "tcd_4"]);
  // Out of reach nothing is asked, and all that is drawn is read anew once the home is back.
  while (waits.length > 0) waits.shift()?.();
  await settle();
  kernel.calls.length = 0;
  cards.reach(false, false);
  cards.openAgain();
  assert.equal(kernel.calls.length, 0);
  cards.reach(true, false);
  assert.equal(kernel.asked("card.list").length, 4);
  cards.end();
  cards.read("tcd_1");
  assert.equal(kernel.asked("card.list").length, 4);
});
