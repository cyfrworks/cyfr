// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";
import { fixtureId } from "../../test/fixture-names.ts";

import { FILE_BYTES, type State, Thread, attachment } from "../src/thread.ts";
import { FakeKernel, refusal } from "./home.ts";

const OWN = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const SHARED = "sth_01a09fee-045b-770b-b745-a62792bb8798";
const ME = "usr_1";
const sent = (thread = OWN, seq = 4) => ({ "message.send": { sent: { message: "msg_1", seq, thread } }, "thread.stop": { stopped: { turn: "t" } } });
/** Words as a person writes them, for everyone in the thread, with nothing else. */
const words = (text: string, more: object = {}) => ({ text, aside: false, files: [], ...more });
const message = (id: string, body: string, author: object) => ({ message: { id, body, author, at: 1 } });
const bodies = ({ items }: State) => items.map((item) => ("said" in item ? [item.place, item.said.mine, item.said.body] : "card" in item ? [item.place, item.card.title] : [item.place, "stopped"]));

test("the first message says which thread is today's, whose history stands before it", async () => {
  const kernel = new FakeKernel(sent());
  const thread = new Thread(kernel.as, () => {});
  assert.equal(kernel.reading.size, 0);
  assert.deepEqual(await thread.send(words("What is the weather?")), { message: "msg_1" });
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
  await thread.send(words("And tomorrow?"));
  assert.deepEqual(kernel.asked("message.send").at(-1), { body: "And tomorrow?", thread: OWN });
});

test("a message that its thread said before its sending was answered stays as the thread said it, and one it did not has no time until it does", async () => {
  let kernel!: FakeKernel;
  let isSaid = true;
  kernel = new FakeKernel({ "message.send": () => {
    if (isSaid) kernel.says(OWN, { message: { id: "msg_1", body: "hi", author: { person: ME }, at: 7 } }, 4);
    return { sent: { message: "msg_1", seq: isSaid ? 4 : 5, thread: OWN } };
  } });
  const thread = new Thread(kernel.as, () => {}, OWN);
  const times = () => thread.state.items.map((item) => ("said" in item ? item.said.at : undefined));
  await thread.send(words("hi"));
  assert.deepEqual(times(), [7]);
  isSaid = false;
  await thread.send(words("hi"));
  assert.deepEqual(times(), [7, undefined]);
  kernel.says(OWN, { message: { id: "msg_1", body: "hi", author: { person: ME }, at: 9 } }, 5);
  assert.deepEqual(times(), [7, 9]);
});

test("today's thread found in the list is taken for the one that was meant, once", async () => {
  const kernel = new FakeKernel(sent());
  const thread = new Thread(kernel.as, () => {});
  thread.adopt(OWN);
  thread.adopt(SHARED);
  assert.deepEqual([...kernel.reading.keys()], [OWN]);
  await thread.send(words("hi"));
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
  assert.equal(thread.state.trouble, "You may read this thread no more. Ask someone who can to let you in again.");
  // Opened again it is not shown to them. In one of their own nobody can add them.
  for (const [of, says] of [[SHARED, "This thread is gone, or you are not in it any more. Somebody who is can add you."], [OWN, "Your CYFR has nothing to show of this thread: it is gone, or not yours to read."]] as const) {
    const again = new Thread(kernel.as, () => {}, of, ME);
    kernel.reading.get(of)?.end("refused");
    assert.deepEqual([again.state.trouble, again.state.isOver], [says, true]);
  }
});

test("what others say in a shared thread is theirs, and a card stands where it was put", () => {
  const kernel = new FakeKernel();
  const thread = new Thread(kernel.as, () => {}, SHARED, ME);
  kernel.says(SHARED, message("m1", "mine", { person: ME }), 1);
  kernel.says(SHARED, message("m2", "theirs", { person: "usr_2" }), 2);
  const card = { id: "tcd_1", card_kind: "task", title: "Move", at: 1, author: { aqua: ME } };
  kernel.says(SHARED, { card }, 3);
  kernel.says(SHARED, message("m3", "after", { person: ME }), 4);
  assert.deepEqual(bodies(thread.state), [[1, true, "mine"], [2, false, "theirs"], [3, "Move"], [4, true, "after"]]);
});

test("what is said to one's Aqua alone beside a shared thread is no part of it, and the next message is", async () => {
  const kernel = new FakeKernel({ "message.send": ({ aside, thread }: { aside?: boolean; thread: string }) => ({ sent: { message: aside ? "msg_a" : "msg_b", seq: aside ? 1 : 9, thread: aside ? OWN : thread } }) });
  const thread = new Thread(kernel.as, () => {}, SHARED, ME);
  kernel.says(SHARED, message("m1", "theirs", { person: "usr_2" }), 1);
  assert.deepEqual(await thread.send(words("what do you make of this?", { aside: true })), { message: "msg_a", asked: { message: "msg_a", thread: OWN } });
  // Neither its place nor its thread is this one's: what stood there stands, and it is said where it went.
  assert.deepEqual([bodies(thread.state), thread.state.thread, [...kernel.reading.keys()]], [[[1, false, "theirs"]], SHARED, [SHARED]]);
  assert.deepEqual(await thread.send(words("to everyone")), { message: "msg_b" });
  assert.deepEqual(kernel.asked("message.send").at(-1), { body: "to everyone", thread: SHARED });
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
      const saying = thread.send(words("hi"));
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
  assert.deepEqual(await thread.send(words("hi")), { why: "Wait a moment." });
  assert.deepEqual([kernel.calls.length, thread.state], [1, { items: [] }]);
  kernel.answers = sent(OWN);
  await thread.send(words("See attached.", { files: [{ name: "a.txt", media_type: "text/plain", base64: "aGk=" }], aside: true }));
  assert.deepEqual(kernel.asked("message.send").at(-1), { body: "See attached.", attachments: [{ name: "a.txt", media_type: "text/plain", base64: "aGk=" }], aside: true });
  assert.equal(thread.state.trouble, undefined);
  const [first] = thread.state.items;
  assert.deepEqual(first && "said" in first && first.said.attachments, [{ name: "a.txt", media_type: "text/plain", size: 2 }]);
  await thread.stop();
  assert.deepEqual(kernel.asked("thread.stop"), [{ thread: OWN }]);
  thread.end();
  assert.equal(kernel.reading.size, 0);
});

test("a file of a message's is read a piece at a time and whole, and no further once nobody waits for it", async () => {
  const of = { thread: SHARED, message: fixtureId("msg", 1), index: 1 };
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
