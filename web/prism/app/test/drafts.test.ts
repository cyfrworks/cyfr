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
  assert.deepEqual([next.at("one").draft, next.at("one").unsent.map(({ draft }) => draft)], [words("see this"), [words("and this", { aside: true })]]);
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
  assert.equal(held(), '[["one","typed now",false],["one","from before",true]]');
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
