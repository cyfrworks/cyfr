// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";
import { readFileSync } from "node:fs";
import { fixtureId } from "../../test/fixture-names.ts";

import { FILE_BYTES, type State, Thread, attachment, forgets } from "../src/thread.ts";
import { FILES } from "../src/thread-view.ts";
import { Refused } from "../src/kernel.ts";
import type { Plain, Stage } from "../../shared/src/port.ts";
import { FakeKernel, refusal } from "./home.ts";

const OWN = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const SHARED = "sth_01a09fee-045b-770b-b745-a62792bb8798";
const ME = "usr_1";
const sent = (thread = OWN, seq = 4) => ({ "message.send": { sent: { message: "msg_1", seq, thread } }, "thread.stop": { stopped: { turn: "t" } } });
/** Words as a person writes them, for everyone in the thread, with nothing else. */
const words = (text: string, more: object = {}) => ({ text, aside: false, files: [], ...more });
const message = (id: string, body: string, author: object) => ({ message: { id, body, author, at: 1 } });
/** Says `draft` in `thread` as that says it. */
const sends = (thread: Thread, draft: Parameters<Thread["says"]>[0], key?: string) => thread.send(thread.says(draft), key);
const bodies = ({ items }: State) => items.map((item) => ("said" in item ? [item.place, item.said.mine, item.said.body] : "tile" in item ? [item.place, item.tile.title] : [item.place, "stopped"]));

test("the first message says which thread is today's, whose history stands before it", async () => {
  const kernel = new FakeKernel(sent());
  const thread = new Thread(kernel.as, () => {});
  assert.equal(kernel.reading.size, 0);
  assert.deepEqual(await sends(thread, words("What is the weather?")), { message: "msg_1" });
  assert.deepEqual(kernel.calls, [["message.send", { body: "What is the weather?", zone: 0 - new Date().getTimezoneOffset() }]]);

  // The home replays what it holds: what was said before stands before, and nothing stands twice.
  kernel.says(OWN, message("msg_0", "Good morning", { person: ME }), 1);
  kernel.says(OWN, message("msg_1", "What is the weather?", { person: ME }), 4);
  kernel.says(OWN, { turn: { id: "t", state: "working" } }, 5);
  assert.equal(thread.working, true);
  kernel.says(OWN, message("msg_2", "Sunny.", { aqua: ME }), 6);
  kernel.says(OWN, { turn: { id: "t", state: "answered" } }, 7);
  assert.equal(thread.working, false);
  assert.deepEqual(bodies(thread.state), [[1, true, "Good morning"], [4, true, "What is the weather?"], [6, false, "Sunny."]]);
  await sends(thread, words("And tomorrow?"));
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
  await sends(thread, words("hi"));
  assert.deepEqual(times(), [7]);
  isSaid = false;
  await sends(thread, words("hi"));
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
  await sends(thread, words("hi"));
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
  assert.equal(thread.state.trouble, "You can no longer read this thread. Ask someone who can to give you access again.");
  // That one does not open is no word of whether they sit there.
  for (const one of [SHARED, OWN]) {
    const again = new Thread(kernel.as, () => {}, one, ME);
    kernel.reading.get(one)?.end("refused");
    assert.deepEqual([again.state.trouble, again.state.isOver], ["This thread can’t be read just now. Open it again in a moment.", undefined]);
  }
});

test("what others say in a shared thread is theirs, and a tile stands where it was put", () => {
  const kernel = new FakeKernel();
  const thread = new Thread(kernel.as, () => {}, SHARED, ME);
  kernel.says(SHARED, message("m1", "mine", { person: ME }), 1);
  kernel.says(SHARED, message("m2", "theirs", { person: "usr_2" }), 2);
  const tile = { id: "til_1", tile_kind: "task", title: "Move", at: 1, author: { aqua: ME } };
  kernel.says(SHARED, { tile }, 3);
  kernel.says(SHARED, message("m3", "after", { person: ME }), 4);
  assert.deepEqual(bodies(thread.state), [[1, true, "mine"], [2, false, "theirs"], [3, "Move"], [4, true, "after"]]);
});

test("what is said to one's Aqua alone beside a shared thread is no part of it, and the next message is", async () => {
  const kernel = new FakeKernel({ "message.send": ({ aside, thread }: { aside?: boolean; thread: string }) => ({ sent: { message: aside ? "msg_a" : "msg_b", seq: aside ? 1 : 9, thread: aside ? OWN : thread } }) });
  const thread = new Thread(kernel.as, () => {}, SHARED, ME);
  kernel.says(SHARED, message("m1", "theirs", { person: "usr_2" }), 1);
  assert.deepEqual(await sends(thread, words("what do you make of this?", { aside: true })), { message: "msg_a", asked: { message: "msg_a", thread: OWN } });
  // Neither its place nor its thread is this one's: what stood there stands, and it is said where it went.
  assert.deepEqual([bodies(thread.state), thread.state.thread, [...kernel.reading.keys()]], [[[1, false, "theirs"]], SHARED, [SHARED]]);
  assert.deepEqual(await sends(thread, words("to everyone")), { message: "msg_b" });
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
      const saying = sends(thread, words("hi"));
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
  assert.deepEqual(await sends(thread, words("hi")), { why: "Wait a moment." });
  assert.deepEqual([kernel.calls.length, thread.state], [1, { items: [] }]);
  kernel.answers = sent(OWN);
  await sends(thread, words("See attached.", { files: [{ name: "a.txt", media_type: "text/plain", base64: "aGk=" }], aside: true }));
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

test("a message is said under the key its sender gives, and a refusal says with its reason whether the thing left, and whether anybody knows", async () => {
  const kernel = new FakeKernel(sent());
  const thread = new Thread(kernel.as, () => {}, OWN);
  await sends(thread, words("first"), "k1");
  await sends(thread, words("first"), "k1");
  assert.deepEqual(kernel.keys, ["k1", "k1"]);
  const refused = async (answer: unknown) => {
    kernel.answers["message.send"] = () => Promise.reject(answer);
    return sends(thread, words("again"), "k2");
  };
  // Its host took it no more: it never left, and is said in the next session.
  assert.deepEqual(await refused(refusal("epoch_over", "This session is over.", "stale")), { why: "This session is over.", later: true });
  // Its answer did not come: nobody here knows.
  assert.deepEqual(await refused(refusal("uncertain", "This CYFR's answer was lost: this may or may not have been done.", "uncertain")), { why: "This CYFR's answer was lost: this may or may not have been done.", lost: true });
  // The home's own no is neither: it was not done, and why is said.
  assert.deepEqual(await refused(refusal("too_long", "That is too long.")), { why: "That is too long." });
  // Trouble of the home's own that met it before its owner had it, as that the first saying is still being answered, says nothing of it: it is asked again.
  const met = (cls: Plain, reason: string, stage: Stage) => refused(new Refused({ class: cls, reason, message: "No.", stage }));
  for (const [cls, reason, stage] of [["unavailable", "closing", "room"], ["unavailable", "call_in_progress", "once"], ["rate_limited", "rate_limited", "may"], ["internal", "internal", "recorded"], ["unauthenticated", "session_changed", "surface"]] as const) {
    // One that is still being answered was begun: it may have been said by now.
    assert.deepEqual(await met(cls, reason, stage), { why: "No.", again: true, ...(reason === "call_in_progress" && { begun: true }) }, reason);
  }
  // What its owner refused is refused, whatever the class, and so is all that is no trouble.
  for (const [cls, reason, stage] of [["unavailable", "aqua_away", "handler"], ["conflict", "idempotency_key_reused", "once"], ["forbidden", "not_seated", "may"], ["invalid_argument", "malformed_arguments", "shaped"]] as const) {
    assert.deepEqual(await met(cls, reason, stage), { why: "No." }, reason);
  }
});

test("a message is said to the thread that is known as it is first said, by the clock of then, and again as that though the thread is known since", async () => {
  const kernel = new FakeKernel(sent());
  const thread = new Thread(kernel.as, () => {});
  const said = thread.says(words("Good morning"));
  assert.deepEqual(Object.keys(said).sort(), ["body", "zone"]);
  thread.adopt(OWN);
  await thread.send(said, "k1");
  await thread.send(said, "k1");
  assert.deepEqual([kernel.calls.map(([, args]) => args), kernel.keys], [[said, said], ["k1", "k1"]]);
  // What is said from now on is said to it by name.
  assert.equal(thread.says(words("And tomorrow?")).thread, OWN);
});

test("a page that opens a thread out of reach shows what the last page of it had read, and reads it from the home in reach, when the home began again, and when its person may read it no more", () => {
  const kernel = new FakeKernel();
  const opens = (live: boolean, named: "today" | typeof OWN = OWN) => new Thread(kernel.as, () => {}, named === "today" ? undefined : named, ME, live);
  const first = opens(true);
  kernel.says(OWN, message("msg_0", "Good morning", { person: ME }), 1);
  kernel.says(OWN, { turn: { id: "t", state: "working" } }, 2);
  first.end();
  const away = opens(false);
  assert.deepEqual([bodies(away.state), away.working, away.last], [[[1, true, "Good morning"]], true, 2]);
  // Back in reach it is read on, and what the home says again stands once.
  away.reach(true, false);
  kernel.says(OWN, message("msg_0", "Good morning", { person: ME }), 1);
  kernel.says(OWN, message("msg_1", "Sunny.", { aqua: ME }), 3);
  assert.deepEqual(bodies(away.state), [[1, true, "Good morning"], [3, false, "Sunny."]]);
  away.end();
  // Today's thread is known by its name once the list says it.
  const today = opens(false, "today");
  assert.deepEqual(bodies(today.state), []);
  today.adopt(OWN);
  assert.deepEqual(bodies(today.state), [[1, true, "Good morning"], [3, false, "Sunny."]]);
  today.end();
  // In reach nothing of before is shown: the home says it.
  const here = opens(true);
  assert.deepEqual(bodies(here.state), []);
  here.end();
  // Read to nothing in reach, it kept what was read before: a page that has read nothing takes nothing away.
  assert.deepEqual(bodies(opens(false).state), [[1, true, "Good morning"], [3, false, "Sunny."]]);
  // A home that began again has other places for what it says.
  forgets(kernel.as);
  assert.deepEqual(bodies(opens(false).state), []);
  // One its person may read no more is kept no longer.
  const last = opens(true);
  kernel.says(OWN, message("msg_0", "Good morning", { person: ME }), 1);
  kernel.reading.get(OWN)?.end("revoked");
  last.end();
  assert.deepEqual(bodies(opens(false).state), []);
});

test("how many files a message has, and how large one may be, are the numbers the home's own contract has", () => {
  const { operations } = JSON.parse(readFileSync(new URL("../../test/generated/call-arguments.json", import.meta.url), "utf8"));
  const { maxItems, items } = operations["message.send"].properties.attachments;
  // A file is sent in base64, four letters for three bytes: the most letters there may be are that many bytes.
  assert.deepEqual([FILES, FILE_BYTES], [maxItems, (items.properties.base64.maxLength / 4) * 3]);
});
