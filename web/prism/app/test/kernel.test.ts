// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import { CREDIT, Kernel, Refused } from "../src/kernel.ts";
import { type State, Thread } from "../src/thread.ts";

type Json = Record<string, any>;

/** The application's client over a kernel that says what a test scripts. */
function ported() {
  const posted: Json[] = [];
  const told: Json[] = [];
  const kernel = new Kernel((message) => void posted.push(message), {
    sysState: (open, waiting) => void told.push({ open, waiting }),
    frameVerb: (verb) => void told.push(verb),
  });
  return { kernel, posted, told };
}

const THREAD = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const said = (id: string, body: string, author: Json = { aqua: "per_1" }) => ({ message: { at: 1, author, body, id } });
const settle = () => new Promise<void>((resolve) => setImmediate(resolve));

test("a call is asked once with a key of its own, and answered or refused", async () => {
  const { kernel, posted } = ported();
  const sent = kernel.call("message.send", { body: "hi" });
  const stopped = kernel.call("thread.stop", { thread: THREAD });
  const [first, second] = posted as [Json, Json];
  assert.deepEqual({ ...first, idem: "k" }, { t: "op", id: 1, op: "message.send", args: { body: "hi" }, idem: "k" });
  assert.match(first.idem, /^[0-9a-f-]{36}$/);
  assert.notEqual(first.idem, second.idem);

  kernel.heard({ t: "ret", id: 2, refusal: { class: "forbidden", reason: "kernel_only", message: "Only your CYFR's own screen may do that.", stage: "surface" } });
  kernel.heard({ t: "ret", id: 1, ok: { sent: { message: "m", seq: 3, thread: THREAD } } });
  kernel.heard({ t: "ret", id: 1, ok: "twice" });
  assert.deepEqual(await sent, { sent: { message: "m", seq: 3, thread: THREAD } });
  await assert.rejects(stopped, (why: unknown) => why instanceof Refused && why.refusal.reason === "kernel_only" && why.message.startsWith("Only your"));
});

test("a stream is read against credit that is granted again as it is spent", () => {
  const { kernel, posted } = ported();
  const items: unknown[] = [];
  const ended: string[] = [];
  const close = kernel.sub("thread.events", { thread: THREAD }, { item: (item) => items.push(item), end: (reason) => ended.push(reason) }, "7");
  assert.deepEqual(posted, [{ t: "sub", id: 1, stream: "thread.events", args: { thread: THREAD }, credit: CREDIT, cursor: "7" }]);

  for (let seq = 8; seq < 8 + CREDIT; seq++) kernel.heard({ t: "ev", id: 1, seq, data: said(`m${seq}`, "x") });
  assert.equal(items.length, CREDIT);
  assert.deepEqual(posted.slice(1), [
    { t: "credit", id: 1, n: CREDIT / 2 },
    { t: "credit", id: 1, n: CREDIT / 2 },
  ]);
  kernel.heard({ t: "ev", id: 2, seq: 1, data: {} });

  close();
  close();
  kernel.heard({ t: "ev", id: 1, seq: 99, data: {} });
  assert.deepEqual([posted.at(-1), items.length, ended], [{ t: "unsub", id: 1 }, CREDIT, []]);

  kernel.sub("thread.events", { thread: THREAD }, { item() {}, end: (reason) => ended.push(reason) });
  kernel.heard({ t: "end", id: 2, reason: "gap" });
  assert.deepEqual(ended, ["gap"]);
});

test("the application is told that a card is open, and of its frames, and asks for frames and forms", async () => {
  const { kernel, posted, told } = ported();
  kernel.heard({ t: "sys_state", open: true, waiting: 2, title: "never told" });
  kernel.heard({ t: "frame_verb", frame_id: "frm_1", verb: "ready", args: {} });
  kernel.heard("nothing");
  assert.deepEqual(told, [{ open: true, waiting: 2 }, { t: "frame_verb", frame_id: "frm_1", verb: "ready", args: {} }]);

  const opened = kernel.openFrame("t:local.weather-lookup", "tincture");
  const form = kernel.form("secret_form");
  kernel.placeFrame("frm_1", { x: 1, y: 2, width: 3, height: 4 }, true);
  kernel.closeFrame("frm_1");
  assert.deepEqual(posted, [
    { t: "open_frame", id: 1, entry: "t:local.weather-lookup", binding: "tincture" },
    { t: "host", id: 2, act: "secret_form" },
    { t: "place_frame", frame_id: "frm_1", rect: { x: 1, y: 2, width: 3, height: 4 }, visible: true },
    { t: "close_frame", frame_id: "frm_1" },
  ]);
  kernel.heard({ t: "ret", id: 1, ok: { frame_id: "frm_1", entry: "t:local.weather-lookup:0.5.0", title: "Weather Lookup" } });
  kernel.heard({ t: "ret", id: 2, ok: { state: "signing" } });
  assert.equal((await opened).title, "Weather Lookup");
  assert.deepEqual(await form, { state: "signing" });
});

test("a message is said, its thread read from the message on, and the turn followed", async () => {
  const { kernel, posted } = ported();
  const states: State[] = [];
  const thread = new Thread(kernel, (state) => void states.push(state));

  void thread.send("  ");
  assert.equal(posted.length, 0);
  void thread.send("What is the weather?");
  void thread.send("twice");
  assert.deepEqual(posted.map(({ op, args }) => [op, args]), [["message.send", { body: "What is the weather?" }]]);
  assert.equal(thread.state.sending, true);

  kernel.heard({ t: "ret", id: 1, ok: { sent: { message: "msg_1", seq: 4, thread: THREAD } } });
  await settle();
  assert.deepEqual(thread.state, { said: [{ id: "msg_1", mine: true, body: "What is the weather?" }], sending: false, thread: THREAD });
  assert.deepEqual(posted[1], { t: "sub", id: 2, stream: "thread.events", args: { thread: THREAD }, credit: CREDIT, cursor: "4" });

  // The stream says the message again, the turn, and the answer.
  kernel.heard({ t: "ev", id: 2, seq: 4, data: said("msg_1", "What is the weather?", { person: "per_1" }) });
  kernel.heard({ t: "ev", id: 2, seq: 5, data: { turn: { id: "turn_1", state: "working" } } });
  assert.equal(thread.working, true);
  kernel.heard({ t: "ev", id: 2, seq: 6, data: said("msg_2", "Sunny.") });
  kernel.heard({ t: "ev", id: 2, seq: 7, data: { turn: { id: "turn_1", state: "answered" } } });
  assert.equal(thread.working, false);
  assert.deepEqual(thread.state.said, [
    { id: "msg_1", mine: true, body: "What is the weather?" },
    { id: "msg_2", mine: false, body: "Sunny." },
  ]);

  // The next message goes to the thread now known, and opens no second stream.
  void thread.send("And tomorrow?");
  assert.deepEqual(posted.at(-1)?.args, { body: "And tomorrow?", thread: THREAD });
  kernel.heard({ t: "ret", id: posted.at(-1)?.id, ok: { sent: { message: "msg_3", seq: 8, thread: THREAD } } });
  await settle();
  assert.equal(posted.filter(({ t }) => t === "sub").length, 1);
  assert.ok(states.length > 5);
});

test("a turn is stopped, a refusal is said, and a gap is read on from now", async () => {
  const { kernel, posted } = ported();
  const thread = new Thread(kernel, () => {});
  await thread.stop();
  assert.equal(posted.length, 0);

  void thread.send("hi");
  kernel.heard({ t: "ret", id: 1, refusal: { class: "rate_limited", reason: "slow_down", message: "Wait a moment.", stage: "room" } });
  await settle();
  assert.deepEqual(thread.state, { said: [], sending: false, trouble: "Wait a moment." });

  void thread.send("hi");
  kernel.heard({ t: "ret", id: 2, ok: { sent: { message: "msg_1", seq: 1, thread: THREAD } } });
  await settle();
  assert.equal(thread.state.trouble, undefined);
  kernel.heard({ t: "ev", id: 3, seq: 2, data: { turn: { id: "turn_1", state: "waiting" } } });
  assert.equal(thread.working, true);

  void thread.stop();
  assert.deepEqual([posted.at(-1)?.op, posted.at(-1)?.args], ["thread.stop", { thread: THREAD }]);
  kernel.heard({ t: "ret", id: posted.at(-1)?.id, ok: { stopped: { turn: "turn_1" } } });
  kernel.heard({ t: "ev", id: 3, seq: 3, data: { turn: { id: "turn_1", state: "stopped" } } });
  assert.equal(thread.working, false);

  kernel.heard({ t: "end", id: 3, reason: "gap" });
  assert.deepEqual(posted.at(-1), { t: "sub", id: 5, stream: "thread.events", args: { thread: THREAD }, credit: CREDIT });
});
