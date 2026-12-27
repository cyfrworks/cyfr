// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import { FILE_BYTES, type State, Thread, attachment } from "../src/thread.ts";
import { FakeKernel, refusal } from "./home.ts";

const OWN = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const SHARED = "sth_01a09fee-045b-770b-b745-a62792bb8798";
const ME = "usr_1";
const sent = (thread = OWN, seq = 4) => ({ "message.send": { sent: { message: "msg_1", seq, thread } }, "thread.stop": { stopped: { turn: "t" } } });
const message = (id: string, body: string, author: object) => ({ message: { id, body, author, at: 1 } });
const bodies = ({ items }: State) => items.map((item) => ("said" in item ? [item.place, item.said.mine, item.said.body] : [item.place, item.card.revision]));

test("the first message says which thread is today's, whose history stands before it", async () => {
  const kernel = new FakeKernel(sent());
  const thread = new Thread(kernel.as, () => {});
  assert.equal(kernel.reading.size, 0);
  assert.equal(await thread.send("  "), undefined);
  const saying = thread.send("What is the weather?");
  assert.equal(await thread.send("twice"), undefined);
  assert.equal(await saying, "msg_1");
  assert.deepEqual(kernel.calls, [["message.send", { body: "What is the weather?" }]]);

  // The home replays what it holds: what was said before stands before, and nothing stands twice.
  kernel.says(OWN, message("msg_0", "Good morning", { person: ME }), 1);
  kernel.says(OWN, message("msg_1", "What is the weather?", { person: ME }), 4);
  kernel.says(OWN, { turn: { id: "t", state: "working" } }, 5);
  assert.equal(thread.working, true);
  kernel.says(OWN, message("msg_2", "Sunny.", { aqua: ME }), 6);
  kernel.says(OWN, { turn: { id: "t", state: "answered" } }, 7);
  assert.equal(thread.working, false);
  assert.deepEqual(bodies(thread.state), [[1, true, "Good morning"], [4, true, "What is the weather?"], [6, false, "Sunny."]]);
  await thread.send("And tomorrow?");
  assert.deepEqual(kernel.asked("message.send").at(-1), { body: "And tomorrow?", thread: OWN });
});

test("today's thread found in the list is taken for the one that was meant, once", async () => {
  const kernel = new FakeKernel(sent());
  const thread = new Thread(kernel.as, () => {});
  thread.adopt(OWN);
  thread.adopt(SHARED);
  assert.deepEqual([...kernel.reading.keys()], [OWN]);
  await thread.send("hi");
  assert.deepEqual(kernel.asked("message.send"), [{ body: "hi", thread: OWN }]);
});

test("a reader that fell behind reads the thread anew, and one who lost their seat reads no more", () => {
  const kernel = new FakeKernel();
  const thread = new Thread(kernel.as, () => {}, SHARED, ME);
  kernel.says(SHARED, message("m1", "old", { person: ME }), 1);
  kernel.reading.get(SHARED)?.reread();
  assert.deepEqual(thread.state.items, []);
  kernel.says(SHARED, message("m2", "new", { person: "usr_2" }), 900);
  assert.deepEqual(bodies(thread.state), [[900, false, "new"]]);
  kernel.reading.get(SHARED)?.end("revoked");
  assert.equal(thread.state.trouble, "You are in this thread no more.");
});

test("what others say in a shared thread is theirs, and a card that changes keeps its place", () => {
  const kernel = new FakeKernel();
  const thread = new Thread(kernel.as, () => {}, SHARED, ME);
  kernel.says(SHARED, message("m1", "mine", { person: ME }), 1);
  kernel.says(SHARED, message("m2", "theirs", { person: "usr_2" }), 2);
  const card = { card: 3, revision: 1, kind: "task", acts: ["done"], author: { aqua: ME }, content: {} };
  kernel.says(SHARED, { card }, 3);
  kernel.says(SHARED, message("m3", "after", { person: ME }), 4);
  kernel.says(SHARED, { card: { ...card, revision: 2 } }, 5);
  assert.deepEqual(bodies(thread.state), [[1, true, "mine"], [2, false, "theirs"], [3, 2], [4, true, "after"]]);
});

test("a card is acted on as it was seen, and one that changed since says so", async () => {
  const kernel = new FakeKernel({ "card.act": { acted: { revision: 2 } } });
  const thread = new Thread(kernel.as, () => {}, OWN);
  const card = { card: 3, revision: 1, kind: "task", acts: ["done"], author: { aqua: ME }, content: {} };
  await thread.act(card, "done");
  assert.deepEqual(kernel.asked("card.act"), [{ thread: OWN, card: 3, act: "done", seen: 1 }]);
  assert.equal(thread.state.trouble, undefined);
  kernel.answers["card.act"] = { changed: { revision: 2 } };
  await thread.act(card, "done");
  assert.equal(thread.state.trouble, "That card changed before you pressed. Look again.");
});

test("what is said to one's Aqua alone beside a shared thread is no part of it, and the next message is", async () => {
  const kernel = new FakeKernel({ "message.send": ({ aside, thread }: { aside?: boolean; thread: string }) => ({ sent: { message: aside ? "msg_a" : "msg_b", seq: aside ? 1 : 9, thread: aside ? OWN : thread } }) });
  const thread = new Thread(kernel.as, () => {}, SHARED, ME);
  kernel.says(SHARED, message("m1", "theirs", { person: "usr_2" }), 1);
  assert.equal(await thread.send("what do you make of this?", [], true), "msg_a");
  // Neither its place nor its thread is this one's: what stood there stands, and it is said where it went.
  assert.deepEqual([bodies(thread.state), thread.state.thread, thread.state.sending, [...kernel.reading.keys()]], [[[1, false, "theirs"]], SHARED, false, [SHARED]]);
  assert.match(thread.state.elsewhere ?? "", /today's thread/);
  await thread.send("to everyone");
  assert.deepEqual([kernel.asked("message.send").at(-1), thread.state.elsewhere], [{ body: "to everyone", thread: SHARED }, undefined]);
  kernel.says(SHARED, message("m2", "theirs too", { person: "usr_2" }), 10);
  assert.deepEqual(bodies(thread.state), [[1, false, "theirs"], [9, true, "to everyone"], [10, false, "theirs too"]]);
});

test("a thread nobody looks at any more reads nothing and changes nothing, whatever was on its way", async () => {
  for (const named of [undefined, OWN]) {
    for (const outcome of [{ sent: { message: "m", seq: 1, thread: OWN } }, refusal("slow_down", "Wait.")]) {
      let answer = (_: unknown) => {};
      const kernel = new FakeKernel({ "message.send": new Promise((resolve) => (answer = resolve)), "thread.stop": refusal("x", "No.") });
      let drawn = 0;
      const thread = new Thread(kernel.as, () => drawn++, named);
      const saying = thread.send("hi");
      const stopping = thread.stop();
      thread.end();
      const before = drawn;
      answer(outcome);
      await Promise.all([saying, stopping]);
      thread.adopt(OWN);
      assert.deepEqual([kernel.reading.size, drawn, thread.state.items], [0, before, []]);
    }
  }
});

test("a refusal is said and nothing is shown as said, a turn is stopped, and what is attached is carried", async () => {
  const kernel = new FakeKernel({ "message.send": refusal("slow_down", "Wait a moment.") });
  const states: State[] = [];
  const thread = new Thread(kernel.as, (state) => void states.push(state));
  await thread.stop();
  assert.equal(await thread.send("hi"), undefined);
  assert.deepEqual([kernel.calls.length, thread.state], [1, { items: [], sending: false, trouble: "Wait a moment." }]);
  kernel.answers = sent(SHARED);
  await thread.send("", [{ name: "a.txt", media_type: "text/plain", base64: "aGk=" }], true);
  assert.deepEqual(kernel.asked("message.send").at(-1), { body: "", attachments: [{ name: "a.txt", media_type: "text/plain", base64: "aGk=" }], aside: true });
  assert.equal(thread.state.trouble, undefined);
  const [first] = thread.state.items;
  assert.deepEqual(first && "said" in first && first.said.attachments, [{ name: "a.txt", media_type: "text/plain", size: 2 }]);
  await thread.stop();
  assert.deepEqual(kernel.asked("thread.stop"), [{ thread: SHARED }]);
  thread.end();
  assert.equal(kernel.reading.size, 0);
});

test("a file of a message's is read a piece at a time and whole, and no further once nobody waits for it", async () => {
  const of = { thread: SHARED, message: "msg_1", index: 1 };
  const whole = new Uint8Array(70_000).map((_, at) => at % 251);
  const piece = (bytes: Uint8Array, more: object) => ({ piece: { name: "a.bin", media_type: "x/y", size: whole.length, base64: Buffer.from(bytes).toString("base64"), ...more } });
  const kernel = new FakeKernel({ "message.attachment": ({ from = 0 }: { from?: number }) => piece(whole.subarray(from, from + 32_768), from + 32_768 < whole.length ? { next: from + 32_768 } : {}) });
  assert.deepEqual(await attachment(kernel.as, of, () => false), whole);
  assert.deepEqual(kernel.asked("message.attachment"), [of, { ...of, from: 32_768 }, { ...of, from: 65_536 }]);

  kernel.calls.length = 0;
  assert.equal(await attachment(kernel.as, of, () => true), undefined);
  assert.equal(kernel.calls.length, 1);

  // One that is empty is whole at once. One of more than a message carries, or that never ends, is given up.
  const says = (answer: object) => attachment(new FakeKernel({ "message.attachment": answer }).as, of, () => false);
  const two = new Uint8Array(2);
  assert.deepEqual(await says(piece(new Uint8Array(), { size: 0 })), new Uint8Array());
  for (const answer of [piece(two, { size: FILE_BYTES + 1, next: 2 }), piece(two, { size: 9, next: 2 }), piece(two, { size: 9 }), piece(two, { size: 9, next: 4 }), piece(new Uint8Array(), { size: 9, next: 0 })]) await assert.rejects(says(answer));
  await assert.rejects(says(refusal("piece_invalid", "Nothing is read from there.")), /./);
});
