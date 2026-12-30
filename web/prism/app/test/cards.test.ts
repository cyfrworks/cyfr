// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A thread's cards over a kernel that answers as a test says: what a person
// reads of one, what an answer and a dismissal ask the home for, and what
// is said where the home did not answer.

import assert from "node:assert/strict";
import { test } from "node:test";

import { Cards, cardView } from "../src/cards.ts";
import type { Card } from "../src/gen/card.ts";
import { fixtureId } from "../../test/fixture-names.ts";
import { FakeKernel, refusal } from "./home.ts";
import { Page, page, settle } from "./page.ts";

type Json = Record<string, any>;
const OWN = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const SHARED = OWN.replace("thr_", "sth_");
const ME = "usr_01a09fee-045b-770b-b745-a62792bb8701";
/** What a card that has nothing inside it holds. */
const NOTHING = "0".repeat(16);
const SHOWN = { aqua: (person: string) => (person === ME ? "Your Aqua" : "bob’s Aqua") };
/** Has the home say that the cards of a thread changed, as it does whoever changed one. */
const changed = (kernel: FakeKernel, thread: string) => kernel.says(`cards.changes ${thread}`, { item: { refresh: false, data: { id: thread, kind: "reset", revision: 2, at: "2026-12-05T09:41:00Z" } } }, 2);

const card = (id: string, more: Partial<Card> = {}): Card => ({ card: id, by: ME, key: "C1", revision: 1, holds: NOTHING, card_kind: "note", title: "Kept", text: "", mark: "open", stands: "open", waits: false, asks: "none", after: [], made_at: 1, ...more });
const where = (more: Partial<Card> = {}): Card => card(fixtureId("tcd", 1), { card_kind: "question", title: "Where should it run?", text: "I recommend **Fly**.", waits: true, asks: "one", choices: ["Netlify", "Fly"], question: "3f9a0c1d2e4b5a69", ...more });

/** A home that holds `cards`, and answers what is done with them as `acts` says. */
function home(cards: Card[], acts: unknown = (args: Json) => ({ acted: { cards: args.acts.map(() => ({ card: fixtureId("tcd", 1), revision: 2 })) } })) {
  page();
  const held = new Map(cards.map((one) => [one.card, one]));
  /** All inside a card, however deep, that is not dropped. */
  const within = (outer: string): Card[] => [...held.values()].filter((one) => one.inside === outer && one.stands !== "dropped").flatMap((one) => [one, ...within(one.card)]);
  const kernel = new FakeKernel({
    "card.list": ({ card: id, inside }: Json) => (inside ? { cards: { cards: within(inside) } } : held.has(id) ? { cards: { cards: [held.get(id)] } } : refusal("thread_card_not_found", "There is no such card.", "not_found")),
    "card.act": acts,
  });
  return { kernel, held };
}
const drawn = async (cards: Cards, id: string, placed?: { title: string; card_kind: string; by(): string }, brief?: true): Promise<Page> => {
  const view = cardView(cards, id, { ...SHOWN, ...(placed ? { placed } : {}), ...(brief ? { brief } : {}) });
  await settle();
  return view.element as unknown as Page;
};
const choices = (on: Page) => on.classed("tc-choice").map((choice) => [choice.textContent, (choice.tagged("input")[0] as Page).checked]);
/** Presses Dismiss once, and waits for what that shows. */
const press = async (on: Page) => {
  on.button("Dismiss").click();
  await settle();
};
const armed = (on: Page) => on.tagged("button").some((made) => made.says === "Dismiss: press again");
/** What is said to go with a card once it is dismissed. */
const goes = (on: Page) => on.classed("tc-goes")[0]?.tagged("li").map((one) => one.textContent);
/** What stands at Dismiss once it is pressed: that it reads, what it asks, or what stood in the way. */
const note = (on: Page) => on.classed("asks").map((held) => held.textContent).join();
const said = (on: Page) => [on.classed("tc-said")[0]?.textContent, on.classed("trouble").map((trouble) => trouble.textContent).join("")];

test("a card is read of the home by whoever draws it, and shows what it says, what it asks and how it stands", async () => {
  const { kernel } = home([where(), card(fixtureId("tcd", 2), { card_kind: "task", title: "Write the pages", key: "C2", mark: "done", stands: "done" })]);
  const cards = new Cards(kernel.as, OWN);
  const first = cardView(cards, fixtureId("tcd", 1), { ...SHOWN, placed: { title: "Where should it run?", card_kind: "question", by: () => "Your Aqua" } }).element as unknown as Page;
  // Until the home has answered, it is what the thread said of it, and that it is being read.
  assert.equal(first.classed("tc-head")[0]?.textContent, "Your AquaquestionWhere should it run?Reading this card…");
  await settle();
  assert.deepEqual(kernel.calls, [["card.list", { thread: OWN, card: fixtureId("tcd", 1) }]]);
  assert.equal(first.classed("tc-head")[0]?.textContent, "Your Aquaquestion · C1Waits for youWhere should it run?I recommend Fly.");
  assert.equal(first.tagged("strong")[0]?.textContent, "Fly");
  assert.deepEqual(choices(first), [["Netlify", false], ["Fly", false]]);
  assert.deepEqual((first.tagged("input") as Page[]).map((input) => input.getAttribute("type")), ["radio", "radio"]);

  const done = await drawn(cards, fixtureId("tcd", 2));
  assert.equal(done.textContent, "Your Aquatask · C2DoneWrite the pagesDismiss");
  assert.equal(done.classed("acts")[0]?.hidden, true);
  assert.equal(done.tagged("textarea").length, 0);
  // The same card drawn twice, in the thread and on its canvas, is read once.
  await drawn(cards, fixtureId("tcd", 1));
  assert.equal(kernel.asked("card.list").length, 2);
});

test("an answer names the question that was read, and the card is then shown as the home has it", async () => {
  const { kernel, held } = home([where()]);
  const made = await drawn(new Cards(kernel.as, OWN), fixtureId("tcd", 1));
  made.button("Answer").click();
  await settle();
  assert.deepEqual([kernel.asked("card.act"), said(made)], [[], ["", "Pick an answer, or write one."]]);

  (made.tagged("input")[1] as Page).checked = true;
  (made.tagged("textarea")[0] as Page).value = "  It keeps the old addresses.  ";
  held.set(fixtureId("tcd", 1), where({ revision: 2, waits: false, answer: { picked: ["Fly"], words: "It keeps the old addresses.", at: 1_800_000_000_000 } }));
  made.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("card.act"), [{ thread: OWN, acts: [{ answer: { card: fixtureId("tcd", 1), question: "3f9a0c1d2e4b5a69", picked: [1], words: "It keeps the old addresses." } }] }]);
  assert.deepEqual(said(made), ["Told your Aqua.", ""]);
  assert.match(made.classed("tc-answer")[0]?.textContent ?? "", /^Answered Fly · It keeps the old addresses\. · /);
  // What was answered asks no more.
  assert.deepEqual([made.classed("tc-form")[0]?.hidden, made.tagged("textarea").length], [true, 0]);
});

test("a question of words takes words alone, several choices are several, and in a shared thread nobody's Aqua is said to be told", async () => {
  const { kernel } = home([where({ asks: "many" }), card(fixtureId("tcd", 2), { card_kind: "question", title: "When?", waits: true, asks: "words", question: "00000000000000aa" })]);
  const cards = new Cards(kernel.as, SHARED);
  const many = await drawn(cards, fixtureId("tcd", 1));
  assert.deepEqual((many.tagged("input") as Page[]).map((input) => input.getAttribute("type")), ["checkbox", "checkbox"]);
  assert.equal(many.classed("pill")[0]?.textContent, "Waits for an answer");
  for (const input of many.tagged("input") as Page[]) input.checked = true;
  many.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("card.act")[0]?.acts, [{ answer: { card: fixtureId("tcd", 1), question: "3f9a0c1d2e4b5a69", picked: [0, 1] } }]);
  assert.deepEqual(said(many), ["Answered here for everyone. Nobody’s Aqua was started.", ""]);

  const words = await drawn(cards, fixtureId("tcd", 2));
  assert.equal(words.tagged("input").length, 0);
  words.button("Answer").click();
  assert.deepEqual(said(words), ["", "Write an answer first."]);
  (words.tagged("textarea")[0] as Page).value = "Friday";
  words.button("Answer").click();
  await settle();
  assert.deepEqual(kernel.asked("card.act")[1]?.acts, [{ answer: { card: fixtureId("tcd", 2), question: "00000000000000aa", words: "Friday" } }]);
});

test("a card that changed under an answer says so and is read again, and what was written stays while the question is the same", async () => {
  const { kernel, held } = home([where()], { refused: { reason: "stale", at: 0, revision: 2 } });
  const cards = new Cards(kernel.as, OWN);
  const made = await drawn(cards, fixtureId("tcd", 1));
  const words = made.tagged("textarea")[0] as Page;
  words.value = "Our own box";
  // Its Aqua gave it other words to go by, and asks the same.
  held.set(fixtureId("tcd", 1), where({ revision: 2, params: "{\"column\":\"doing\"}" }));
  made.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(said(made), ["", "This card changed while you looked at it. Read it as it is now."]);
  assert.deepEqual([kernel.asked("card.list").length, made.tagged("textarea")[0] === words, words.value], [2, true, "Our own box"]);

  // Once it asks another question, nothing picked or written for the old one is left to be sent as an answer to it.
  held.set(fixtureId("tcd", 1), where({ revision: 3, choices: ["Fly", "Our own box"], question: "ffffffffffffffff" }));
  cards.read(fixtureId("tcd", 1));
  await settle();
  assert.deepEqual([choices(made), made.tagged("textarea")[0]?.value], [[["Fly", false], ["Our own box", false]], ""]);

  kernel.answers["card.act"] = refusal("thread_card_answered", "This was answered already.");
  (made.tagged("input")[0] as Page).checked = true;
  made.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([said(made), kernel.asked("card.list").length], [["", "This was answered already."], 4]);
});

test("what comes late of a question that is past leaves alone what is said of the one that is asked now", async () => {
  for (const answer of [{ acted: { cards: [{ card: fixtureId("tcd", 1), revision: 2 }] } }, refusal("unavailable", "Your CYFR is busy.", "unavailable")]) {
    let answers!: (answer: unknown) => void;
    const { kernel, held } = home([where()], () => new Promise((resolve) => (answers = resolve)));
    const cards = new Cards(kernel.as, OWN);
    const made = await drawn(cards, fixtureId("tcd", 1));
    (made.tagged("input")[0] as Page).checked = true;
    made.button("Answer").click();
    // Its Aqua asks something else before that is answered.
    held.set(fixtureId("tcd", 1), where({ revision: 3, question: "ffffffffffffffff" }));
    cards.read(fixtureId("tcd", 1));
    await settle();
    made.button("Answer").click();
    const now = ["", "Pick an answer, or write one."];
    assert.deepEqual(said(made), now);
    answers(answer);
    for (let turn = 0; turn < 3; turn++) await settle();
    assert.deepEqual(said(made), now);
  }
});

test("a card that cannot be read says so with the way to try again, and one that is gone says that", async () => {
  const { kernel, held } = home([where()]);
  kernel.answers["card.list"] = refusal("unavailable", "Your CYFR is busy. Try again.", "unavailable");
  const cards = new Cards(kernel.as, OWN);
  const made = await drawn(cards, fixtureId("tcd", 1), { title: "Where should it run?", card_kind: "question", by: () => "Your Aqua" });
  assert.equal(made.classed("tc-head")[0]?.textContent, "Your AquaquestionWhere should it run?Your CYFR is busy. Try again.Try again");
  assert.deepEqual([made.classed("trouble")[0]?.getAttribute("role"), made.classed("acts")[0]?.hidden], ["alert", true]);
  kernel.answers["card.list"] = () => ({ cards: { cards: [held.get(fixtureId("tcd", 1))] } });
  made.button("Try again").click();
  await settle();
  assert.deepEqual(choices(made), [["Netlify", false], ["Fly", false]]);

  // One that was read and cannot be read again stands as it was read, and says that it may be another.
  kernel.answers["card.list"] = refusal("unavailable", "Your CYFR is busy. Try again.", "unavailable");
  changed(kernel, OWN);
  await settle();
  assert.match(made.classed("tc-head")[0]?.textContent ?? "", /Where should it run\?.*Your CYFR is busy\. Try again\. It may be another by now\.Read again$/);
  assert.deepEqual(choices(made), [["Netlify", false], ["Fly", false]]);

  kernel.answers["card.list"] = refusal("thread_card_not_found", "There is no such card.", "not_found");
  const gone = await drawn(cards, fixtureId("tcd", 9), { title: "Old", card_kind: "note", by: () => "bob’s Aqua" });
  assert.equal(gone.classed("tc-head")[0]?.textContent, "bob’s AquanoteOldThis card is in this thread no more.");
});

test("a dismissal is asked for twice, and drops the card for good", async () => {
  const { kernel, held } = home([where()]);
  const made = await drawn(new Cards(kernel.as, OWN), fixtureId("tcd", 1));
  await press(made);
  assert.deepEqual([kernel.asked("card.act"), note(made)], [[], "Dismiss: press again"]);
  held.set(fixtureId("tcd", 1), where({ revision: 2, waits: false, stands: "dropped" }));
  made.button("Dismiss: press again").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("card.act"), [{ thread: OWN, acts: [{ dismiss: { card: fixtureId("tcd", 1), seen: 1, holds: NOTHING } }] }]);
  assert.deepEqual(said(made), ["Dismissed. Your Aqua was told.", ""]);
  assert.equal(made.classed("pill")[0]?.textContent, "Dismissed");
  assert.deepEqual([made.classed("tc-form")[0]?.hidden, made.classed("acts")[0]?.hidden], [true, true]);
});

test("cards are read four at a time, all that is drawn is read again when the home says the cards changed, and none once nobody draws them", async () => {
  const all = Array.from({ length: 6 }, (_, nth) => card(fixtureId("tcd", nth), nth === 5 ? { mark: "done", stands: "done" } : {}));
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
  changed(kernel, OWN);
  // One that stood closed is read as well: its Aqua may have opened it again.
  assert.deepEqual(kernel.asked("card.list").map(({ card: id }) => id), [fixtureId("tcd", 1), fixtureId("tcd", 2), fixtureId("tcd", 3), fixtureId("tcd", 4)]);
  while (waits.length > 0) {
    waits.shift()?.();
    await settle();
  }
  assert.deepEqual(kernel.asked("card.list").map(({ card: id }) => id), [fixtureId("tcd", 1), fixtureId("tcd", 2), fixtureId("tcd", 3), fixtureId("tcd", 4), fixtureId("tcd", 5)]);
  // Out of reach nothing is asked, and all that is drawn is read anew once the home is back.
  kernel.calls.length = 0;
  cards.reach(false, false);
  changed(kernel, OWN);
  assert.equal(kernel.calls.length, 0);
  cards.reach(true, false);
  assert.equal(kernel.asked("card.list").length, 4);
  cards.end();
  assert.equal(kernel.reading.has(`cards.changes ${OWN}`), false);
  cards.read(fixtureId("tcd", 1));
  assert.equal(kernel.asked("card.list").length, 4);
});

test("two people who have a shared card open both see it answered once one of them answers, without the other doing anything", async () => {
  const { kernel, held } = home([where()]);
  // Each page follows the thread's cards for itself.
  const follows: { item(item: unknown, seq: string): void }[] = [];
  const follow = kernel.follow.bind(kernel);
  kernel.follow = (stream, subject, on) => (follows.push(on), follow(stream, subject, on));
  const [hers, his] = [new Cards(kernel.as, SHARED), new Cards(kernel.as, SHARED)];
  const [her, him] = [await drawn(hers, fixtureId("tcd", 1)), await drawn(his, fixtureId("tcd", 1))];
  (him.tagged("textarea")[0] as Page).value = "half an answer";
  (her.tagged("input")[1] as Page).checked = true;
  held.set(fixtureId("tcd", 1), where({ revision: 2, waits: false, answer: { picked: ["Fly"], words: "", at: 1_800_000_000_000 } }));
  her.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  // The home says to everyone who follows that the cards changed.
  for (const on of follows) on.item({ item: { refresh: false, data: { id: SHARED, kind: "reset", revision: 2, at: "" } } }, "2");
  for (let turn = 0; turn < 3; turn++) await settle();
  for (const page of [her, him]) {
    assert.match(page.classed("tc-answer")[0]?.textContent ?? "", /^Answered Fly · /);
    assert.deepEqual([page.classed("tc-form")[0]?.hidden, page.tagged("textarea").length, page.classed("pill").length], [true, 0, 0]);
  }
  // A card its Aqua opened again asks again, on a page that last read it closed.
  held.set(fixtureId("tcd", 1), where({ revision: 3, question: "ffffffffffffffff" }));
  for (const on of follows) on.item({ item: { refresh: false, data: { id: SHARED, kind: "reset", revision: 3, at: "" } } }, "3");
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([choices(him), him.classed("pill")[0]?.textContent], [[["Netlify", false], ["Fly", false]], "Waits for an answer"]);
});

test("what the home took is final on the page at once, in every drawing, whatever becomes of the reading that follows", async () => {
  for (const reread of ["late", "refused"]) {
    const { kernel, held } = home([where()]);
    const cards = new Cards(kernel.as, OWN);
    const [first, second] = [await drawn(cards, fixtureId("tcd", 1)), await drawn(cards, fixtureId("tcd", 1))];
    let answer = (_: unknown) => {};
    kernel.answers["card.list"] = reread === "late" ? new Promise((resolve) => (answer = resolve)) : refusal("unavailable", "Your CYFR is busy. Try again.", "unavailable");
    (first.tagged("input")[0] as Page).checked = true;
    first.button("Answer").click();
    for (let turn = 0; turn < 3; turn++) await settle();
    for (const page of [first, second]) assert.deepEqual([page.classed("tc-form")[0]?.hidden, page.tagged("textarea").length, page.classed("pill").length, page.classed("acts")[0]?.hidden], [true, 0, 0, false], reread);
    assert.equal(kernel.asked("card.act").length, 1);
    if (reread === "refused") {
      // The card stands as the home took it, and says that it could not be read again, with the way to do so.
      assert.match(second.classed("tc-head")[0]?.textContent ?? "", /Your CYFR is busy\. Try again\. It may be another by now\.Read again$/);
      continue;
    }
    held.set(fixtureId("tcd", 1), where({ revision: 2, waits: false, answer: { picked: ["Netlify"], words: "", at: 1_800_000_000_000 } }));
    answer({ cards: { cards: [held.get(fixtureId("tcd", 1))] } });
    for (let turn = 0; turn < 3; turn++) await settle();
    assert.match(second.classed("tc-answer")[0]?.textContent ?? "", /^Answered Netlify · /);
  }
});

test("a card drawn where it may be cut off is read there and offers nothing to press, and a dismissal sends the card its first press was of", async () => {
  const { kernel, held } = home([where({ by: "usr_other" })], { refused: { reason: "stale", at: 0, revision: 2 } });
  const cards = new Cards(kernel.as, SHARED);
  const brief = await drawn(cards, fixtureId("tcd", 1), undefined, true);
  // On a canvas it says who put it, what it asks and that it waits: what opens it whole stands beside it, outside what may be cut.
  assert.equal(brief.classed("tc-head")[0]?.textContent, "bob’s Aquaquestion · C1Waits for an answerWhere should it run?I recommend Fly.");
  assert.deepEqual([brief.tagged("input").length, brief.tagged("textarea").length, brief.tagged("button").length], [0, 0, 0]);

  // The home has another card by the second press, and this page has not heard so: the press sends what it was of, and the home refuses it.
  const whole = await drawn(cards, fixtureId("tcd", 1));
  await press(whole);
  held.set(fixtureId("tcd", 1), where({ by: "usr_other", revision: 2, title: "Where should all of it run?" }));
  whole.button("Dismiss: press again").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([kernel.asked("card.act"), said(whole)], [[{ thread: SHARED, acts: [{ dismiss: { card: fixtureId("tcd", 1), seen: 1, holds: NOTHING } }] }], ["", "This card changed while you looked at it. Read it as it is now."]]);
  assert.equal(whole.tagged("h3")[0]?.textContent, "Where should all of it run?");

  // A card that became another between the presses takes the first press back: the button asks anew, and nothing is sent by one press.
  await press(whole);
  held.set(fixtureId("tcd", 1), where({ by: "usr_other", revision: 3, title: "Where?" }));
  changed(kernel, SHARED);
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([whole.tagged("h3")[0]?.textContent, armed(whole)], ["Where?", false]);
  await press(whole);
  // So does something placed inside it, which changes nothing the card itself says: the home says only that the cards changed.
  assert.equal(armed(whole), true);
  changed(kernel, SHARED);
  assert.equal(armed(whole), false);
  assert.equal(kernel.asked("card.act").length, 1);
  kernel.answers["card.act"] = { acted: { cards: [{ card: fixtureId("tcd", 1), revision: 4 }] } };
  await press(whole);
  whole.button("Dismiss: press again").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("card.act").at(-1), { thread: SHARED, acts: [{ dismiss: { card: fixtureId("tcd", 1), seen: 3, holds: NOTHING } }] });
});

test("a card read before the stream began is held against what the stream first says, and read again unless it is the same there", async () => {
  const { kernel, held } = home([where(), card(fixtureId("tcd", 2)), card(fixtureId("tcd", 3), { mark: "done", stands: "done" })]);
  const cards = new Cards(kernel.as, OWN);
  const made = await drawn(cards, fixtureId("tcd", 1));
  await drawn(cards, fixtureId("tcd", 2));
  await drawn(cards, fixtureId("tcd", 3));
  kernel.calls.length = 0;
  // Someone answered between this page's reading and the stream's beginning: the stream says the card as answered, and never that it changed.
  held.set(fixtureId("tcd", 1), where({ revision: 2, waits: false, answer: { picked: ["Fly"], words: "", at: 1_800_000_000_000 } }));
  const says = (data: Json, seq: number) => kernel.says(`cards.changes ${OWN}`, { item: { refresh: true, data } }, seq);
  says({ id: fixtureId("tcd", 1), kind: "card", revision: 2, stands: "open", waits: false }, 1);
  says({ id: fixtureId("tcd", 2), kind: "card", revision: 1, stands: "open", waits: false }, 2);
  assert.equal(kernel.calls.length, 0);
  kernel.says(`cards.changes ${OWN}`, { snapshot: { at: 1, revision: 2 } }, 3);
  await settle();
  // The one that is the same there is not read again. The one the stream does not draw cannot be told to be the same, and is.
  assert.deepEqual(kernel.asked("card.list").map(({ card: id }) => id), [fixtureId("tcd", 1), fixtureId("tcd", 3)]);
  assert.match(made.classed("tc-answer")[0]?.textContent ?? "", /^Answered Fly · /);
});

test("cards that the home follows no more say why, and are followed again and read anew once their person asks, or once the home is back", async () => {
  const { kernel, held } = home([where()]);
  const cards = new Cards(kernel.as, OWN);
  const made = await drawn(cards, fixtureId("tcd", 1));
  const stopped = cards.stopped as unknown as Page;
  const stream = `cards.changes ${OWN}`;
  assert.equal(stopped.textContent, "");
  kernel.stops(stream, "too_many");
  assert.equal(stopped.textContent, "Too much is open at once to read this thread’s cards. Close a tab or a page, then read it again.Try again");
  assert.equal(stopped.children[0] instanceof Page && stopped.children[0].getAttribute("role"), "status");
  // What was read stands, and what changed since is read as the stream begins again.
  assert.equal(choices(made).length, 2);
  held.set(fixtureId("tcd", 1), where({ revision: 2, waits: false, stands: "done", mark: "done" }));
  kernel.calls.length = 0;
  stopped.button("Try again").click();
  assert.deepEqual([stopped.textContent, kernel.calls.length], ["", 0]);
  kernel.says(stream, { item: { refresh: true, data: { id: fixtureId("tcd", 1), kind: "card", revision: 2, stands: "done", waits: false } } }, 1);
  await settle();
  assert.deepEqual([kernel.asked("card.list").length, made.classed("pill")[0]?.textContent], [1, "Done"]);

  // A home that went out of reach and is back is followed again unasked, and nothing is said any more.
  kernel.stops(stream, "ended");
  assert.equal(stopped.textContent, "Your CYFR stopped sending this thread’s cards. Read it again.Try again");
  cards.reach(false, false);
  const before = kernel.reading.get(stream);
  cards.reach(true, false);
  assert.deepEqual([stopped.textContent, kernel.reading.get(stream) === before], ["", false]);
  // So is one that was started again.
  kernel.stops(stream, "ended");
  cards.reach(false, true);
  assert.equal(stopped.textContent, "");
  cards.end();
});

test("an acknowledgement that comes after a newer reading brings no older question back, and a reading that then fails leaves the newest that is known", async () => {
  let acknowledge = (_: unknown) => {};
  const { kernel, held } = home([where()], new Promise((resolve) => (acknowledge = resolve)));
  const cards = new Cards(kernel.as, SHARED);
  const made = await drawn(cards, fixtureId("tcd", 1));
  (made.tagged("input")[0] as Page).checked = true;
  made.button("Answer").click();
  await settle();
  // The answer was taken at revision 2, and its Aqua asked another question at revision 3 before the page heard of either.
  held.set(fixtureId("tcd", 1), where({ revision: 3, title: "And where should it sleep?", question: "ffffffffffffffff" }));
  changed(kernel, SHARED);
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.equal(made.tagged("h3")[0]?.textContent, "And where should it sleep?");
  kernel.answers["card.list"] = refusal("unavailable", "Your CYFR is busy. Try again.", "unavailable");
  acknowledge({ acted: { cards: [{ card: fixtureId("tcd", 1), revision: 2 }] } });
  for (let turn = 0; turn < 3; turn++) await settle();
  // Nothing is said of it that was done to the question before: it was not answered, here or anywhere.
  assert.deepEqual(said(made), ["", "Your CYFR is busy. Try again. It may be another by now."]);
  // The newer question stands, still asked, and says that it could not be read again.
  assert.deepEqual([made.tagged("h3")[0]?.textContent, choices(made).length, made.classed("pill")[0]?.textContent], ["And where should it sleep?", 2, "Waits for an answer"]);
  assert.match(made.classed("tc-head")[0]?.textContent ?? "", /It may be another by now\.Read again$/);
});

test("a card's words ask the kernel for nothing: a link is its words with its address beside them, and code is not copied by a press", async () => {
  const { kernel } = home([card(fixtureId("tcd", 1), { text: "Read [the terms](https://example.test/terms) first.\n\n```\nrm -rf /\n```" })]);
  const made = await drawn(new Cards(kernel.as, OWN), fixtureId("tcd", 1));
  const text = made.classed("tc-text")[0] as Page;
  assert.equal(text.textContent, "Read the terms (https://example.test/terms) first.rm -rf /");
  assert.deepEqual([text.tagged("button").length, kernel.hosted], [0, []]);
});

test("a first press of Dismiss is let go when its person turns to something else, and what it held on to with it", async () => {
  const { kernel } = home([where()]);
  const made = await drawn(new Cards(kernel.as, OWN), fixtureId("tcd", 1));
  await press(made);
  made.button("Dismiss: press again").dispatch("blur");
  assert.equal(armed(made), false);
  // However long it is left, the next press is a first press again.
  await press(made);
  assert.deepEqual([kernel.asked("card.act"), armed(made)], [[], true]);
});

test("a dismissal names every card that goes with the one it is of before it asks for the second press", async () => {
  const inside = [card(fixtureId("tcd", 2), { key: "C2", title: "Pack", inside: fixtureId("tcd", 1) }), card(fixtureId("tcd", 3), { key: "C3", title: "Books", inside: fixtureId("tcd", 2), mark: "done", stands: "done" })];
  const { kernel } = home([card(fixtureId("tcd", 1), { title: "Move", holds: "3f9a0c1d2e4b5a69" })]);
  const alone = kernel.answers["card.list"] as (args: Json) => unknown;
  // The home says what is inside in two pages, and the second is a while in coming.
  let second = () => {};
  const pages = ({ inside: outer, after }: Json) => (after === undefined ? { cards: { cards: [inside[0]], next: fixtureId("tcd", 2) } } : new Promise((resolve) => (second = () => resolve({ cards: { cards: outer === fixtureId("tcd", 1) && after === fixtureId("tcd", 2) ? [inside[1]] : [] } }))));
  kernel.answers["card.list"] = (args: Json) => (args.inside ? pages(args) : alone(args));
  const made = await drawn(new Cards(kernel.as, SHARED), fixtureId("tcd", 1));
  await press(made);
  // Not all of it is known yet: a second press is asked for by nothing, and only reads it anew.
  await press(made);
  assert.deepEqual([armed(made), note(made), kernel.asked("card.act")], [false, "Reading what is inside this card…", []]);
  second();
  await settle();
  assert.deepEqual([armed(made), goes(made)], [true, ["C2 · Pack", "C3 · Books"]]);
  // It is said for as long as the press stands.
  made.button("Dismiss: press again").dispatch("blur");
  assert.deepEqual([armed(made), note(made)], [false, ""]);
  // A press that was let go while its cards were read asks nothing once they are.
  await press(made);
  made.button("Dismiss").dispatch("blur");
  second();
  await settle();
  assert.deepEqual([armed(made), note(made)], [false, ""]);

  // Where it cannot be read what goes too, that is said, and nothing is asked.
  kernel.answers["card.list"] = refusal("unavailable", "Your CYFR is busy. Try again.", "unavailable");
  await press(made);
  // It is said where Dismiss was pressed, and nothing under the card moves for it.
  assert.deepEqual([armed(made), note(made), said(made)], [false, "Your CYFR is busy. Try again.", ["", ""]]);

  kernel.answers["card.list"] = (args: Json) => (args.inside ? { cards: { cards: inside } } : alone(args));
  await press(made);
  assert.deepEqual([goes(made), said(made)], [["C2 · Pack", "C3 · Books"], ["", ""]]);
  made.button("Dismiss: press again").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("card.act"), [{ thread: SHARED, acts: [{ dismiss: { card: fixtureId("tcd", 1), seen: 1, holds: "3f9a0c1d2e4b5a69" } }] }]);
  assert.deepEqual([note(made), said(made)], ["", ["Dismissed here for everyone.", ""]]);
});

test("that a question was answered here is said beside that question, and never beside a newer one that a peer answered or that waits", async () => {
  const newer = { title: "And where should it sleep?", question: "ffffffffffffffff" };
  const answer = { picked: ["Netlify"], words: "", at: 1_800_000_000_000 };
  const cases: [string, Partial<Card>][] = [
    ["a peer answered another question", { revision: 4, waits: false, answer, ...newer }],
    ["the same words are asked anew", { revision: 4 }],
  ];
  for (const late of [true, false]) {
    for (const [what, now] of cases) {
      let acknowledge = (_: unknown) => {};
      const { kernel, held } = home([where()], new Promise((resolve) => (acknowledge = resolve)));
      const made = await drawn(new Cards(kernel.as, SHARED), fixtureId("tcd", 1));
      const acked = async () => {
        acknowledge({ acted: { cards: [{ card: fixtureId("tcd", 1), revision: 2 }] } });
        for (let turn = 0; turn < 3; turn++) await settle();
      };
      (made.tagged("input")[1] as Page).checked = true;
      made.button("Answer").click();
      await settle();
      if (!late) {
        held.set(fixtureId("tcd", 1), where({ revision: 2, waits: false, answer: { ...answer, picked: ["Fly"] } }));
        await acked();
        assert.deepEqual(said(made), ["Answered here for everyone. Nobody’s Aqua was started.", ""], what);
      }
      held.set(fixtureId("tcd", 1), where(now));
      changed(kernel, SHARED);
      for (let turn = 0; turn < 3; turn++) await settle();
      if (late) await acked();
      assert.deepEqual([made.tagged("h3")[0]?.textContent, said(made)], [now.title ?? "Where should it run?", ["", ""]], `${what}, ${late ? "before" : "after"} the home's word of the answer came`);
    }
  }
});

test("an answer to a question that is another by now says that the card changed, beside what it asks now", async () => {
  const { kernel, held } = home([where()], { refused: { reason: "stale", at: 0, revision: 2 } });
  const made = await drawn(new Cards(kernel.as, OWN), fixtureId("tcd", 1));
  (made.tagged("textarea")[0] as Page).value = "Our own box";
  held.set(fixtureId("tcd", 1), where({ revision: 2, title: "Where should all of it run?", question: "ffffffffffffffff" }));
  made.button("Answer").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([made.tagged("h3")[0]?.textContent, said(made)], ["Where should all of it run?", ["", "This card changed while you looked at it. Read it as it is now."]]);
});
