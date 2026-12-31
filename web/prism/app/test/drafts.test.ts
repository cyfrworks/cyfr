// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import { type Draft, Drafts, type Outcome, dayOf } from "../src/drafts.ts";

/** A host that holds `most` letters. */
function host(most = Infinity) {
  let held = "";
  const drafts = new Drafts({ draft: (text) => text.length <= most && ((held = text), true) });
  return { drafts, held: () => held };
}
const words = (text: string, more: Partial<Draft> = {}): Draft => ({ text, aside: false, files: [], ...more });
const files = [{ name: "a.txt", media_type: "text/plain", base64: "aGk=" }];

test("a draft that did not go is given back whole where nothing was begun since, and else lies apart: nothing of it is in the one that was begun", async () => {
  const secret = words("what do you make of Bob?", { aside: true, files, pointing: { revision: 1, nodes: ["bracket"] } });
  for (const next of [undefined, words("Hello all"), words("", { files: [] , aside: true })]) {
    const desk = host().drafts.at("one");
    let answer!: (outcome: Outcome) => void;
    desk.write(secret);
    const sent: Draft[] = [];
    const sending = desk.send((draft) => (sent.push(draft), new Promise((resolve) => (answer = resolve))));
    // What is written from now on is another: it is for everyone, and carries nothing.
    assert.deepEqual([desk.draft, desk.sending], [words(""), secret]);
    if (next) desk.write(next);
    // Another is not sent before this one is answered.
    assert.equal(await desk.send(async () => ({ message: "never" })), undefined);
    answer({ why: "Wait a moment." });
    await sending;
    assert.deepEqual([sent, desk.draft, desk.unsent, desk.sending], [[secret], next ?? secret, next ? [{ draft: secret, why: "Wait a moment." }] : [], undefined]);
    // Sent again from there, it is what it was.
    const [apart] = desk.unsent;
    if (!apart) continue;
    await desk.send(async (draft) => (sent.push(draft), { message: "m1" }), apart);
    assert.deepEqual([sent[1], desk.draft, desk.unsent], [secret, next, []]);
  }
});

test("the host is given the words, and whom they are for, of all that is not said yet, and no file", async () => {
  const { drafts, held } = host();
  drafts.at("one").write(words("see this", { files }));
  drafts.at("two").write(words("", { files }));
  assert.equal(held(), '[["one","see this",false]]');
  // On its way it is held still: whoever loads the page again before it is answered finds it.
  let answer!: (outcome: Outcome) => void;
  const sending = drafts.at("one").send(() => new Promise((resolve) => (answer = resolve)));
  drafts.at("one").write(words("and this", { aside: true }));
  assert.equal(held(), '[["one","see this",false],["one","and this",true]]');
  answer({ message: "m1" });
  await sending;
  assert.equal(held(), '[["one","and this",true]]');

  const next = host().drafts;
  next.restore('[["one","see this",false],["one","and this",true]]');
  // What was written last is written on.
  assert.deepEqual([next.at("one").draft, next.at("one").unsent.map(({ draft }) => draft)], [words("and this", { aside: true }), [words("see this")]]);
});

test("where the host holds less than all of them, those written longest ago are not held", () => {
  const { drafts, held } = host(40);
  for (const thread of ["one", "two", "one", "three"]) drafts.at(thread).write(words(`in ${thread}`));
  assert.equal(held(), '[["three","in three",false]]');
  assert.equal(drafts.at("two").draft.text, "in two");
  // One that is more than it holds leaves nothing that was written before in its place.
  drafts.at("four").write(words("x".repeat(60)));
  assert.equal(held(), "");
});

test("what did not go is as old as when it was written: coming back late, it takes the place of nothing newer", async () => {
  const { drafts, held } = host(60);
  const desk = drafts.at("one");
  let answer!: (outcome: Outcome) => void;
  desk.write(words("a".repeat(30)));
  const sending = desk.send(() => new Promise((resolve) => (answer = resolve)));
  desk.write(words("b".repeat(30)));
  const newer = JSON.stringify([["one", "b".repeat(30), false]]);
  assert.equal(held(), newer);
  answer({ why: "Wait a moment." });
  await sending;
  assert.deepEqual([held(), desk.draft.text[0], desk.unsent.length], [newer, "b", 1]);
});

test("a draft is as old as its words: files that come for it, whom it is for and that it is sent take the place of nothing newer", async () => {
  const older = words("a".repeat(30));
  const files = [{ name: "a.txt", media_type: "text/plain", base64: "aGk=" }];
  const again = (more: Partial<Draft>) => (drafts: Drafts) => drafts.at("one").write({ ...older, ...more });
  for (const does of [
    (drafts: Drafts) => drafts.at("one").picks(async () => ({ files })),
    again({ aside: true }),
    again({ pointing: { revision: 1, nodes: ["bracket"] } }),
    async (drafts: Drafts) => {
      again({})(drafts);
      await drafts.at("one").send(async () => ({ why: "Wait a moment." }));
    },
  ]) {
    const { drafts, held } = host(60);
    drafts.at("one").write(older);
    drafts.at("two").write(words("b".repeat(30)));
    const newer = JSON.stringify([["two", "b".repeat(30), false]]);
    assert.equal(held(), newer);
    await does(drafts);
    assert.deepEqual([held(), drafts.at("one").draft.text], [newer, older.text]);
    // Other words are newer.
    drafts.at("one").write(words("c".repeat(30)));
    assert.equal(held(), JSON.stringify([["one", "c".repeat(30), false]]));
  }
});

test("files are of the draft they were asked for from then on: it goes with them or is let go without them, and no other has them", async () => {
  const desk = host().drafts.at("one");
  const waits: ((chosen: { files: typeof files; why?: string }) => void)[] = [];
  const called: AbortSignal[] = [];
  const pick = () => desk.picks((signal) => (called.push(signal), new Promise((resolve) => waits.push(resolve))));
  const sent: Draft[] = [];
  const say = async (draft: Draft): Promise<Outcome> => (sent.push(draft), { message: "m1" });
  const secret = words("for you alone", { aside: true });
  desk.write(secret);
  const picking = pick();
  // It is not sent before they are there, and may be written on meanwhile.
  assert.deepEqual([await desk.send(say), sent, desk.draft], [undefined, [], secret]);
  desk.write({ ...secret, text: "for you alone, and look" });
  waits[0]?.({ files });
  await picking;
  await desk.send(say);
  assert.deepEqual([sent, desk.draft], [[{ ...secret, text: "for you alone, and look", files }], words("")]);

  // Let go of, it goes without them, and what comes of them later is no draft's.
  desk.write(secret);
  const late = pick();
  desk.without();
  await desk.send(say);
  desk.write(words("to everyone"));
  waits[1]?.({ files });
  await late;
  assert.deepEqual([called[1]?.aborted, sent.at(-1), desk.draft], [true, secret, words("to everyone")]);

  // One that did not go lies apart where the one being written, though empty yet, has files coming.
  let answer!: (outcome: Outcome) => void;
  desk.write(secret);
  const sending = desk.send(() => new Promise((resolve) => (answer = resolve)));
  const last = pick();
  answer({ why: "Wait a moment." });
  await sending;
  waits[2]?.({ files, why: "b.txt is empty." });
  await last;
  assert.deepEqual([desk.draft, desk.unsent.map(({ draft }) => draft), desk.last], [words("", { files }), [secret], { why: "b.txt is empty." }]);
});

test("what was written before it was known which thread it is in is that thread's once it is known, beside what lay there", () => {
  const { drafts, held } = host();
  drafts.at("one").write(words("from before", { aside: true }));
  const desk = drafts.at(dayOf(7));
  desk.shows = () => {};
  desk.write(words("typed now"));
  assert.deepEqual(drafts.days(), [7]);
  drafts.binds(dayOf(7), "one");
  // The one that is on the screen stays there, with its words.
  assert.equal(drafts.at("one"), desk);
  assert.deepEqual([desk.draft, desk.unsent.map(({ draft }) => draft), drafts.days()], [words("typed now"), [words("from before", { aside: true })], []]);
  assert.equal(held(), '[["one","from before",true],["one","typed now",false]]');
});

test("nothing is kept of a thread its person sits in no more, nor given back to it by an answer that comes later", async () => {
  const { drafts, held } = host();
  const desk = drafts.at("one");
  let answer!: (outcome: Outcome) => void;
  desk.write(words("private", { aside: true }));
  const sending = desk.send(() => new Promise((resolve) => (answer = resolve)));
  desk.write(words("more"));
  drafts.at("two").write(words("stays"));
  drafts.keeps((thread) => thread !== "one");
  answer({ why: "You sit there no more." });
  await sending;
  desk.write(words("late"));
  assert.deepEqual([desk.isOver, desk.held(), held()], [true, [], '[["two","stays",false]]']);
  // Let in again, they begin anew.
  assert.deepEqual([drafts.at("one").isOver, drafts.at("one").held()], [false, []]);
});

test("what the host held in another shape is taken for no words", () => {
  for (const held of ["half a thought", "{}", '["one"]', '[["one",1,false]]', '[["one","text"]]']) {
    const { drafts } = host();
    drafts.restore(held);
    assert.deepEqual(drafts.at("one").held(), [], held);
  }
});

test("forgotten, nothing that was written lies anywhere: not at the host, not on a desk that was open, and not on the one that is opened next", () => {
  const { drafts, held } = host();
  const [one, other] = [drafts.at("one"), drafts.at("other")];
  one.write(words("a line"));
  other.write(words("and"));
  other.gives({ draft: words("one that did not go"), why: "Not now." });
  other.write(words("and another"));
  for (const kept of ["a line", "and another", "one that did not go"]) assert.ok(held().includes(kept), kept);
  drafts.forget();
  assert.deepEqual([held(), one.draft, other.draft, other.unsent, one.isOver], ["", words(""), words(""), [], true]);
  // What is written on a desk that was open then goes nowhere.
  one.write(words("late"));
  assert.deepEqual([held(), one.draft], ["", words("")]);
  assert.deepEqual([drafts.at("one").draft, drafts.at("one") === one], [words(""), false]);
});
