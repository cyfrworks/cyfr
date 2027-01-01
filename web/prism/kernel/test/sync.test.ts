// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import { utf8 } from "../src/bytes.ts";
import { Confirmations } from "../src/confirm.ts";
import { CREDIT, FRAME_BYTES, SILENCE_MS } from "../src/sync.ts";
import { VAULT_PUT } from "../../test/fixture-calls.ts";
import { fixtureId } from "../../test/fixture-names.ts";
import { BUILT, FakeStore, type Json, OTHER, SESSION, keeps, settle, wired, wiredWithMalformedCalls } from "./fakes.ts";

const confirm = {
  class: "confirmation_required",
  reason: "confirmation_required",
  message: "Confirm this change first.",
  stage: "fresh",
  card: "card_01a09fee-045b-770b-b745-a62792bb8798",
};

test("a socket says hello, and nothing is asked before the home is ready", async () => {
  const { sync, home, told } = wired();
  sync.start();
  const answer = sync.call("message.send", { body: "hi" }, "k1");
  const items: unknown[] = [];
  const stream = sync.sub("thread.events", { thread: "t" }, { ev: (_seq, data) => items.push(data), end() {} }, 1);
  home.last.heard.open();
  home.say({ t: "ret", id: 1, ok: "before agreement" });
  home.say({ t: "ev", id: stream, seq: 1, data: "before agreement" });
  home.say({ t: "ready", activation: "act_1", release: BUILT.release, catalog: "another", session_id: SESSION, app: "app1" });
  assert.deepEqual(home.sent, [{ t: "hello", v: 1 }]);
  assert.deepEqual([items, told.revoked], [[], []]);

  home.say({ t: "ready", activation: "act_1", ...BUILT, session_id: SESSION, session_expires: 1790000000000, app: "app1" });
  assert.deepEqual(told.ready, [{ activation: "act_1", session_id: SESSION, session_expires: 1790000000000, app: "app1" }]);
  assert.deepEqual(told.connected, [true]);
  assert.deepEqual(home.sent[1], { t: "call", id: 1, op: "message.send", args: { body: "hi" }, idem: "k1" });

  home.say({ t: "ret", id: 1, ok: { sent: { seq: 1 } } });
  assert.deepEqual(await answer, { ok: { sent: { seq: 1 } } });
  home.say({ t: "ev", id: stream, seq: 1, data: "after agreement" });
  assert.deepEqual(items, ["after agreement"]);
});

test("eight socket calls can wait for answers, with the kernel's calls first in the queue", () => {
  const { sync, home, clock } = wired();
  sync.start();
  home.greet();
  const calls = () => home.sent.filter(({ t }) => t === "call").map(({ id }) => id);
  for (let id = 1; id <= 10; id++) void sync.call("message.send", { body: "hi" }, `k${id}`, undefined, false, false);
  for (let id = 11; id <= 12; id++) void sync.call("session.list", {}, `k${id}`);
  const active = [1, 2, 3, 4, 5, 6, 7, 8];
  assert.deepEqual(calls(), active);

  home.say({ t: "ret", id: 99, ok: {} });
  assert.deepEqual(calls(), active);
  home.say({ t: "ret", id: 1, ok: {} });
  home.say({ t: "ret", id: 2, ok: {} });
  home.say({ t: "ret", id: 3, ok: {} });
  assert.deepEqual(calls(), [...active, 11, 12, 9]);

  home.last.heard.close();
  clock.advance(250);
  home.greet();
  assert.deepEqual(calls(), [11, 12, 4, 5, 6, 7, 8, 9]);
  home.say({ t: "ret", id: 8, ok: {} });
  assert.deepEqual(calls(), [11, 12, 4, 5, 6, 7, 8, 9, 10]);
  sync.stop("done");
});

test("a call is answered what was done, or why not and with which card", async () => {
  const { sync, home } = wired();
  sync.start();
  home.greet();
  const waits = sync.call("vault.put", VAULT_PUT, "k1");
  const unread = sync.call("vault.put", VAULT_PUT, "k2");
  const again = sync.call("vault.put", VAULT_PUT, "k1", confirm.card);
  assert.deepEqual(home.sent.at(-1), { t: "call", id: 3, op: "vault.put", args: VAULT_PUT, idem: "k1", confirmation: confirm.card });

  home.say({ t: "ret", id: 1, refusal: confirm });
  home.say({ t: "ret", id: 2, refusal: { ...confirm, card: undefined } });
  home.say({ t: "ret", id: 3, ok: { stored: { entry: "e", revision: 1 } } });
  home.say({ t: "ret", id: 3, ok: "twice" });
  assert.deepEqual(await waits, { refusal: confirm });
  assert.deepEqual(await again, { ok: { stored: { entry: "e", revision: 1 } } });
  const outcome = (await unread) as Json;
  assert.deepEqual([outcome.refusal.class, outcome.refusal.reason], ["corrupt", "unreadable_answer"]);
});

test("a stream is sent against its credit, and lane 0 needs none", () => {
  const { sync, home } = wired();
  const cards: unknown[] = [];
  const events: unknown[] = [];
  const ended: string[] = [];
  sync.start();
  home.greet();
  sync.sub("system.cards", {}, { ev: (_seq, data) => cards.push(data), end: (reason) => ended.push(reason) });
  const thread = sync.sub("thread.events", { thread: "t" }, { ev: (seq, data) => events.push([seq, data]), end: (reason) => ended.push(reason) }, 2) as number;
  assert.deepEqual(home.sent.slice(1), [
    { t: "sub", id: 1, stream: "system.cards", args: {} },
    { t: "sub", id: 2, stream: "thread.events", args: { thread: "t" }, credit: 2 },
  ]);

  home.say({ t: "ev", id: 1, seq: 5, data: "card" });
  home.say({ t: "ev", id: 2, seq: "8", data: "said" });
  home.say({ t: "ev", id: 9, seq: 1, data: "nobody's" });
  home.say({ t: "ev", id: 2, data: "no seq" });
  sync.credit(thread, 3);
  sync.credit(1, 3);
  assert.deepEqual(home.sent.at(-1), { t: "credit", id: 2, n: 3 });
  assert.deepEqual([cards, events], [["card"], [["8", "said"]]]);
  assert.deepEqual(ended, []);
});

test("a lost socket is opened again, later each time, and asks again as it asked", async () => {
  const { sync, home, clock, told } = wired();
  sync.start();
  home.greet();
  sync.sub("system.cards", {}, { ev() {}, end() {} });
  sync.sub("thread.events", { thread: "t" }, { ev() {}, end() {} }, 4);
  home.say({ t: "ev", id: 1, seq: 5, data: {} });
  home.say({ t: "ev", id: 2, seq: 8, data: {} });
  const answer = sync.call("message.send", { body: "hi" }, "k1");

  home.last.heard.close();
  assert.deepEqual(told.connected, [true, false]);
  assert.equal(home.sockets.length, 1);
  clock.advance(250);
  assert.equal(home.sockets.length, 2);

  // A socket that never opens is given up after the silence bound, and the wait doubles.
  home.last.heard.close();
  clock.advance(499);
  assert.equal(home.sockets.length, 2);
  clock.advance(1);
  assert.equal(home.sockets.length, 3);

  // Lane 0 is asked for first, then what was called, then the streams that are sent against credit.
  home.greet("app2");
  assert.deepEqual(home.sent, [
    { t: "hello", v: 1, resume: "act_1" },
    { t: "sub", id: 1, stream: "system.cards", args: {}, cursor: 5 },
    { t: "call", id: 3, op: "message.send", args: { body: "hi" }, idem: "k1" },
    { t: "sub", id: 2, stream: "thread.events", args: { thread: "t" }, cursor: 8, credit: 3 },
  ]);
  assert.equal(told.ready.at(-1)?.app, "app2");
  home.say({ t: "ret", id: 3, ok: 1 });
  assert.deepEqual(await answer, { ok: 1 });

  // A home that greets and hangs up is no home that came back: the wait goes on doubling, to its most.
  for (const wait of [1000, 2000, 4000, 8000, 8000]) {
    home.last.heard.close();
    clock.advance(wait - 1);
    assert.equal(home.last.closed, true, `not before ${wait} ms`);
    clock.advance(1);
    home.greet();
  }
  assert.equal(home.sockets.length, 8);

  // Only a socket that held for the silence bound makes the next loss wait the first wait again.
  clock.advance(SILENCE_MS - 1);
  home.say({ t: "ping" });
  clock.advance(1);
  home.last.heard.close();
  clock.advance(250);
  assert.equal(home.sockets.length, 9);
});

test("what no frame holds is refused before it is kept, so nothing of it is ever sent or sent again", async () => {
  const { sync, home, clock, told } = wired();
  sync.start();
  home.greet();
  const cyclic: Json = {};
  cyclic.self = cyclic;
  const ended: string[] = [];
  const on = { ev() {}, end: (reason: string) => void ended.push(reason) };
  for (const args of [{ n: 10n }, cyclic, { half: "\ud83d" }, { ["\udc00"]: 1 }, { big: "x".repeat(4 * FRAME_BYTES) }]) {
    const outcome = (await sync.call("message.send", args, "k1")) as Json;
    assert.deepEqual([outcome.refusal.class, outcome.refusal.reason, outcome.refusal.stage], ["invalid_argument", "unsendable", "surface"]);
    assert.equal(sync.sub("thread.events", args, on, 4), undefined);
  }
  const half = (await sync.call("message.send", { body: "hi" }, "k\ud83d")) as Json;
  assert.equal(half.refusal.reason, "unsendable");
  assert.deepEqual(told.posted, []);
  // A cursor near the frame's edge is counted at its longest, so no later place makes the stream too large to ask for again.
  const edge = { pad: "x".repeat(FRAME_BYTES - 85) };
  assert.equal(sync.sub("thread.events", edge, on, 4, 1), undefined);
  assert.equal(home.sent.length, 1);

  // What is text of a whole pair, or only looks like an escape, is sent as it is.
  assert.equal(typeof sync.sub("thread.events", { ok: "\ud83d\ude00", looks: "\\ud83d", more: "\\\\ud83d" }, on, 4), "number");
  home.last.heard.close();
  clock.advance(250);
  home.greet("app2");
  assert.deepEqual(home.sent.map(({ t }) => t), ["hello", "sub"]);
  assert.equal(told.ready.at(-1)?.app, "app2");
  assert.deepEqual(ended, []);
});

test("credit is counted as the home counts it, and never past that", () => {
  const { sync, home, clock } = wired();
  const heard: unknown[] = [];
  sync.start();
  home.greet();
  const on = { ev: (seq: unknown) => void heard.push(seq), end: (reason: string) => void heard.push(reason) };
  const id = sync.sub("thread.events", { thread: "t" }, on, CREDIT - 1) as number;
  // The home is told of the room there is, and not of what neither end counts.
  sync.credit(id, 5);
  sync.credit(id, 5);
  assert.deepEqual(home.sent.slice(2), [{ t: "credit", id, n: 1 }]);
  home.last.heard.close();
  clock.advance(250);
  home.greet();
  assert.equal(home.sent.at(-1)?.credit, CREDIT);

  // A stream asked for with more than the most has the most, and what comes within it is read.
  const all = sync.sub("thread.events", { thread: "u" }, on, 2 ** 32 - 1) as number;
  assert.equal(home.sent.at(-1)?.credit, CREDIT);
  for (let seq = 1; seq <= CREDIT + 1; seq++) home.say({ t: "ev", id: all, seq, data: {} });
  assert.deepEqual([heard.length, heard.at(-2), heard.at(-1)], [CREDIT + 1, CREDIT, "gap"]);
});

test("a socket that is closing takes nothing more: what is asked by then never left, and is asked on the next", async () => {
  const { sync, home, clock } = wired();
  sync.start();
  home.greet();
  const heard: unknown[] = [];
  const id = sync.sub("thread.events", { thread: "t" }, { ev: (_seq, data) => void heard.push(data), end() {} }, 4) as number;
  const before = home.last.texts.length;
  // The home closes it, and what had arrived before that is still read.
  home.last.closing = true;
  home.say({ t: "ev", id, seq: 1, data: "the last word" });
  sync.credit(id, 1);
  // One that the home answers once is not said to be uncertain either.
  const pairs = { platform: "telegram", bot: fixtureId("ent", 1) };
  const asked = sync.call("channel.pair", pairs, "k1", confirm.card, true);
  assert.deepEqual([heard, home.last.texts.length], [["the last word"], before]);
  home.last.heard.close();
  clock.advance(500);
  home.greet();
  const sent = home.sent.filter(({ t }) => t === "call");
  assert.deepEqual(sent.map(({ op, idem }) => [op, idem]), [["channel.pair", "k1"]]);
  home.say({ t: "ret", id: sent[0]?.id, ok: 1 });
  assert.deepEqual(await asked, { ok: 1 });
});

test("what goes wrong as a call is sent has it asked no second time by itself: whoever asked was told", async () => {
  const { sync, home, clock } = wired();
  sync.start();
  home.greet();
  home.last.broken = true;
  const pairs = { platform: "telegram", bot: fixtureId("ent", 1) };
  await assert.rejects(async () => sync.call("channel.pair", pairs, "k1", confirm.card, true), /InvalidStateError/);
  home.last.heard.close();
  clock.advance(500);
  home.greet();
  assert.deepEqual(home.sent.filter(({ t }) => t === "call"), []);
});

test("a kernel told of another session carries nothing of the last one over: it ends first, and the home hears nothing of it", async () => {
  const { sync, home, clock, told } = wired();
  const ended: string[] = [];
  const on = { ev() {}, end: (reason: string) => void ended.push(reason) };
  sync.start();
  home.greet();
  sync.sub("system.cards", {}, on);
  const thread = sync.sub("thread.events", { thread: "t" }, on, 4) as number;
  const sent = sync.call("message.send", { body: "hi" }, "k1");
  home.last.heard.close();
  // What is asked while there is no socket was asked in the last session too.
  const queued = sync.call("message.send", { body: "ho" }, "k2");
  const late = sync.sub("memory.list", {}, on, 1) as number;

  clock.advance(250);
  home.greet("app2", "act_1", OTHER);
  // The end is told before the next session's word, and by then the kernel is connected again.
  assert.deepEqual([told.revoked, told.ready.map(({ session_id, app }) => [session_id, app]), told.connected], [["session_changed"], [[SESSION, "app1"], [OTHER, "app2"]], [true, false, true]]);
  assert.deepEqual(ended, ["session_changed", "session_changed", "session_changed"]);
  // Of the one that was on its way nobody knows what became of it. The one that waited never left, and was not done.
  const became = async (asked: Promise<unknown>) => (({ refusal }) => [refusal.class, refusal.reason, refusal.stage])((await asked) as Json);
  assert.deepEqual([await became(sent), await became(queued)], [["uncertain", "uncertain", "surface"], ["unauthenticated", "session_changed", "surface"]]);
  for (const id of [thread, late]) {
    sync.credit(id, 1);
    sync.unsub(id);
  }
  assert.deepEqual(home.last.texts, ['{"t":"hello","v":1,"resume":"act_1"}']);
  // Nor is it said when that socket is lost, and what the next session asks is asked again in it.
  const again = sync.call("message.send", { body: "new" }, "k3");
  home.last.heard.close();
  clock.advance(500);
  home.greet("app2", "act_1", OTHER);
  assert.deepEqual(home.sent.slice(1).map(({ idem }) => idem), ["k3"]);
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: 1 });
  assert.deepEqual([await again, told.revoked], [{ ok: 1 }, ["session_changed"]]);
});

test("a session's end asks nothing of the next one: what its hooks and streams do meanwhile is refused, and never sent", async () => {
  const { sync, home, told } = wired();
  sync.start();
  home.greet();
  const outcomes: Promise<unknown>[] = [];
  const id = sync.sub("thread.events", { thread: "t" }, {
    ev() {},
    end() {
      outcomes.push(sync.call("message.send", { body: "hi" }, "k1"));
      sync.unsub(id);
    },
  }, 1) as number;
  // The same socket names another session: it is held to the same.
  home.say({ t: "ready", activation: "act_1", ...BUILT, session_id: OTHER, session_expires: 1, app: "app1" });
  assert.deepEqual([home.sent.slice(2), told.revoked, outcomes.length], [[], ["session_changed"], 1]);
  assert.equal(((await outcomes[0]) as Json).refusal.reason, "no_session");
});

test("an answer that says both what was done and why not says nothing, and what the home leaves out is not made up", async () => {
  const { sync, home, clock } = wired();
  const heard: unknown[] = [];
  sync.start();
  home.greet();
  const both = sync.call("vault.put", VAULT_PUT, "k1");
  home.say({ t: "ret", id: 1, ok: { stored: {} }, refusal: confirm });
  const outcome = (await both) as Json;
  assert.deepEqual([outcome.refusal.class, outcome.refusal.reason, outcome.refusal.card], ["corrupt", "unreadable_answer", undefined]);

  const id = sync.sub("thread.events", { thread: "t" }, { ev: (seq, data) => heard.push([seq, data]), end() {} }, 4);
  home.say({ t: "ev", id, seq: 1 });
  home.say({ t: "ev", id, seq: 2, data: null });
  // A place is a number or its digits, as far as 64 bits count: what is neither is no item, and moves no cursor.
  for (const seq of ["18446744073709551616", "012", "last", "", -1, 1.5, 2 ** 53, null]) home.say({ t: "ev", id, seq, data: "none" });
  home.say({ t: "ev", id, seq: "18446744073709551615", data: "last" });
  assert.deepEqual(heard, [[2, null], ["18446744073709551615", "last"]]);
  home.last.heard.close();
  clock.advance(250);
  home.greet();
  assert.equal(home.sent.at(-1)?.cursor, "18446744073709551615");
});

test("the cards are asked for before every other stream, whenever each was opened", () => {
  const { sync, home, clock } = wired();
  sync.start();
  home.greet();
  sync.sub("thread.events", { thread: "t" }, { ev() {}, end() {} }, 4);
  sync.sub("memory.list", {}, { ev() {}, end() {} }, 0);
  sync.sub("system.cards", {}, { ev() {}, end() {} });
  home.last.heard.close();
  clock.advance(250);
  home.greet();
  assert.deepEqual(home.sent.slice(1).map(({ stream, credit }) => [stream, credit]), [["system.cards", undefined], ["thread.events", 4], ["memory.list", 0]]);
});

test("what the home sends past a stream's credit ends the stream as a gap, and lane 0 is never out of credit", () => {
  const { sync, home } = wired();
  const heard: unknown[] = [];
  sync.start();
  home.greet();
  const cards = sync.sub("system.cards", {}, { ev: (seq) => heard.push(["card", seq]), end: (reason) => heard.push(reason) });
  const thread = sync.sub("thread.events", { thread: "t" }, { ev: (seq) => heard.push(["said", seq]), end: (reason) => heard.push(reason) }, 1) as number;
  for (const seq of [1, 2, 3]) home.say({ t: "ev", id: cards, seq, data: {} });
  home.say({ t: "ev", id: thread, seq: 1, data: {} });

  // More credit is more to send: the stream goes on from where it was.
  sync.credit(thread, 1);
  home.say({ t: "ev", id: thread, seq: 2, data: {} });
  home.say({ t: "ev", id: thread, seq: 3, data: {} });
  home.say({ t: "ev", id: thread, seq: 4, data: {} });
  assert.deepEqual(heard, [["card", 1], ["card", 2], ["card", 3], ["said", 1], ["said", 2], "gap"]);
  assert.deepEqual(home.sent.slice(-2), [{ t: "credit", id: thread, n: 1 }, { t: "unsub", id: thread }]);
});

test("a wait is between half of itself and all of it, and never past eight seconds", () => {
  for (const [random, waits] of [[0, [125, 250, 500, 1000, 2000, 4000, 4000]], [0.5, [187.5, 375]], [1, [250, 500, 1000, 2000, 4000, 8000, 8000]]] as const) {
    const { sync, home, clock } = wired(() => random);
    sync.start();
    for (const [at, wait] of waits.entries()) {
      home.last.heard.close();
      clock.advance(wait - 0.5);
      assert.equal(home.sockets.length, at + 1, `${random}: not before ${wait} ms`);
      clock.advance(0.5);
      assert.equal(home.sockets.length, at + 2, `${random}: at ${wait} ms`);
    }
  }
});

test("a socket that never opens is given up as a silent one is", () => {
  const { sync, home, clock, told } = wired();
  sync.start();
  clock.advance(SILENCE_MS - 1);
  assert.deepEqual([home.sockets.length, home.last.closed], [1, false]);
  clock.advance(1);
  assert.deepEqual([home.last.closed, told.connected], [true, [false]]);
  clock.advance(250);
  assert.equal(home.sockets.length, 2);
});

test("a socket that says nothing for ten seconds is taken for gone", () => {
  const { sync, home, clock, told } = wired();
  sync.start();
  home.greet();
  clock.advance(SILENCE_MS - 1);
  home.say({ t: "ping" });
  assert.deepEqual(home.sent.at(-1), { t: "pong" });
  clock.advance(SILENCE_MS - 1);
  assert.equal(home.last.closed, false);
  clock.advance(1);
  assert.equal(home.last.closed, true);
  assert.deepEqual(told.connected, [true, false]);
  // What a socket that was given up still says is not heard.
  const [gone] = home.sockets;
  gone!.heard.message(JSON.stringify({ t: "revoke", reason: "ended" }));
  assert.deepEqual(told.revoked, []);
  clock.advance(250);
  assert.equal(home.sockets.length, 2);
});

test("a revoke ends every stream and call, and opens nothing again", async () => {
  const { sync, home, clock, told } = wired();
  const ended: string[] = [];
  sync.start();
  home.greet();
  sync.sub("system.cards", {}, { ev() {}, end: (reason) => ended.push(reason) });
  const answer = sync.call("message.send", { body: "hi" }, "k1");
  home.say({ t: "revoke", reason: "signed_out" });

  assert.deepEqual(ended, ["signed_out"]);
  assert.deepEqual(told.revoked, ["signed_out"]);
  // It was on its way: it may have been done.
  assert.equal(((await answer) as Json).refusal.class, "uncertain");
  assert.equal(home.last.closed, true);
  clock.advance(60_000);
  assert.equal(home.sockets.length, 1);

  // What is asked of a session that is over is answered at once, and waits for no socket.
  const late = (await sync.call("message.send", { body: "hi" }, "k2")) as Json;
  assert.deepEqual([late.refusal.class, late.refusal.reason], ["unauthenticated", "no_session"]);

  // Signed in again, it starts afresh.
  sync.start();
  home.last.heard.open();
  home.say({ t: "revoke", reason: "no_session" });
  assert.deepEqual(told.revoked, ["signed_out", "no_session"]);

  // After a revoke there is no session to give way: another's ready ends nothing more.
  sync.start();
  home.greet("app1", "act_1", OTHER);
  assert.deepEqual([told.revoked.length, told.ready.length], [2, 2]);
});

test("a ready that says nothing of a session is none, and one that says half of it is passed over", async () => {
  const { sync, home, clock, told } = wired();
  sync.start();
  const answer = sync.call("message.send", { body: "hi" }, "k1");
  home.last.heard.open();
  for (const half of [
    { session_id: SESSION },
    { session_expires: 1790000000000 },
    { app: "app1" },
    { session_expires: 1790000000000, app: "app1" },
    { session_id: SESSION, app: "app1" },
    { session_id: SESSION, session_expires: 1790000000000 },
    { session_id: null, session_expires: null, app: null },
    { session_id: SESSION, session_expires: null, app: "app1" },
    { session_id: null, session_expires: 1790000000000, app: "app1" },
    { session_id: "ses_1", session_expires: 1790000000000, app: "app1" },
  ]) {
    home.say({ t: "ready", activation: "act_1", ...BUILT, ...half });
  }
  assert.deepEqual([told.ready, told.revoked, home.sent.length], [[], [], 1]);

  // What a home says to whoever carries a chat.
  home.say({ t: "ready", activation: "act_1", ...BUILT });
  assert.deepEqual([told.ready, told.revoked, told.connected], [[], ["no_session"], [false]]);
  assert.equal(((await answer) as Json).refusal.class, "unauthenticated");
  assert.deepEqual([home.sent.length, home.last.closed], [1, true]);
  clock.advance(60_000);
  assert.equal(home.sockets.length, 1);
});

test("a stream the home ends is over", () => {
  const { sync, home } = wired();
  const items: unknown[] = [];
  const ended: string[] = [];
  sync.start();
  home.greet();
  const id = sync.sub("thread.events", { thread: "t" }, { ev: (_seq, data) => items.push(data), end: (reason) => ended.push(reason) }, 1) as number;
  home.say({ t: "end", id, reason: "gap" });
  home.say({ t: "ev", id, seq: 1, data: {} });
  sync.unsub(id);
  assert.deepEqual(ended, ["gap"]);
  assert.equal(home.sent.some(({ t }) => t === "unsub"), false);

  assert.deepEqual(items, []);
});

test("a call that is more than a frame holds is made once at the home's own door for one, under its key", async () => {
  const { sync, home, told } = wiredWithMalformedCalls("message.send");
  sync.start();
  const args = { body: "x".repeat(FRAME_BYTES) };
  assert.equal(((await wired().sync.call("message.send", args, "k1")) as Json).refusal.reason, "no_session");
  home.greet();
  const answers = (door: Json | undefined) => ((told.door = door as typeof told.door), sync.call("message.send", args, "k1") as Promise<Json>);
  assert.deepEqual(await answers({ ok: true, json: async () => ({ sent: { seq: 4 } }) }), { ok: { sent: { seq: 4 } } });
  assert.deepEqual(told.posted, [["/api/v2/call/message.send", JSON.stringify(args), { "idempotency-key": "k1" }]]);
  // What the home refuses is refused in its words. What it did not answer, or not so as to be read, may have been done.
  const refusal = { class: "rate_limited", reason: "slow_down", message: "Wait a moment.", stage: "room" };
  assert.deepEqual(await answers({ ok: false, json: async () => refusal }), { refusal });
  for (const door of [undefined, { ok: false, json: async () => "<html>" }, { ok: true, json: async () => JSON.parse("{") }]) {
    const { refusal } = await answers(door);
    assert.deepEqual([refusal.class, refusal.reason], ["uncertain", "uncertain"]);
  }
  // One that was signed for names its card there too.
  told.door = { ok: true, json: async () => ({ sent: {} }) };
  assert.deepEqual(await sync.call("message.send", args, "k1", confirm.card), { ok: { sent: {} } });
  assert.deepEqual(told.posted.at(-1)?.[2], { "idempotency-key": "k1", "cyfr-confirmation": confirm.card });
  assert.deepEqual([home.sent.length, told.posted.length], [1, 6]);
});

test("the home's door takes a body of a megabyte, however long the call's other words are, and not one byte more", async () => {
  const { sync, home, told } = wiredWithMalformedCalls("message.send");
  sync.start();
  home.greet();
  told.door = { ok: true, json: async () => ({ sent: {} }) };
  const most = 1024 * 1024;
  const body = (bytes: number, letter = "x") => ({ body: letter.repeat((bytes - 11) / utf8(letter).length) });
  // Counted as the bytes that are sent, and not as letters.
  for (const args of [body(most), body(most - 1, "é")]) {
    assert.deepEqual(await sync.call("message.send", args, "k".repeat(64), confirm.card), { ok: { sent: {} } });
  }
  assert.deepEqual(told.posted.map(([, sent]) => utf8(sent).length), [most, most - 1]);
  for (const args of [body(most + 1), body(most + 1, "é")]) {
    const { refusal } = (await sync.call("message.send", args, "k1")) as Json;
    assert.deepEqual([refusal.class, refusal.reason], ["invalid_argument", "unsendable"]);
  }
  assert.deepEqual([told.posted.length, home.sent.some(({ op }) => op === "message.send")], [2, false]);
});

test("a call the home answers once is sent once: its answer lost with the socket, it is uncertain", async () => {
  const { sync, home, clock } = wired();
  sync.start();
  home.greet();
  const card = confirm.card;
  const paired = sync.call("channel.pair", { platform: "telegram", bot: fixtureId("ent", 1) }, "k1", card, true);
  const stored = sync.call("vault.put", VAULT_PUT, "k2", card);
  assert.equal(home.sent.filter(({ t }) => t === "call").length, 2);

  // The socket drops before either is answered.
  home.last.heard.close();
  const outcome = (await paired) as Json;
  assert.deepEqual([outcome.refusal.class, outcome.refusal.reason, outcome.refusal.stage], ["uncertain", "uncertain", "surface"]);

  // One asked while there is no socket was never sent, so it is sent once there is one.
  const queued = sync.call("channel.pair", { platform: "telegram", bot: fixtureId("ent", 2) }, "k3", card, true);
  clock.advance(250);
  home.greet();
  assert.deepEqual(
    home.sent.filter(({ t }) => t === "call").map(({ op, idem }) => [op, idem]),
    [["vault.put", "k2"], ["channel.pair", "k3"]],
  );
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { unpaired: {} } });
  home.say({ t: "ret", id: home.sent.at(-2)?.id, ok: { stored: {} } });
  assert.deepEqual([await queued, await stored], [{ ok: { unpaired: {} } }, { ok: { stored: {} } }]);

  // Nothing of the first pairing is ever sent again.
  home.last.heard.close();
  clock.advance(500);
  home.greet();
  assert.equal(home.sent.some(({ t }) => t === "call"), false);
});

test("a call too large for the socket that has to be signed for is this tab's to sign, and is made again whole", async () => {
  const { sync, home, told } = wired();
  sync.start();
  home.greet();
  const store = new FakeStore();
  const confirmations = new Confirmations(sync, store, "https://accounts.example", () => {}, () => {});
  confirmations.session(SESSION);
  const args = { path: "data/a", content: { text: "x".repeat(300_000) } };
  told.door = { ok: false, json: async () => confirm };
  assert.deepEqual(await confirmations.call("file.write", args, "k1"), { refusal: confirm });
  assert.equal(keeps(store, confirm.card), true);
  told.door = { ok: true, json: async () => ({ written: {} }) };
  const signed = confirmations.signed(confirm.card, 1, "signed");
  await settle();
  const settles = home.sent.at(-1) as Json;
  assert.deepEqual([settles.op, settles.args.card], ["system.settle", confirm.card]);
  home.say({ t: "ret", id: settles.id, ok: { settled: {} } });
  assert.deepEqual((await signed).outcome, { ok: { written: {} } });
  assert.deepEqual(told.posted.at(-1), ["/api/v2/call/file.write", JSON.stringify(args), { "idempotency-key": "k1", "cyfr-confirmation": confirm.card }]);
  assert.equal(keeps(store, confirm.card), false);
});

test("a call that is more than a frame holds waits for its home to be known, on each connection alike", async () => {
  const { sync, home, clock, told } = wired();
  const args = { path: "data/a.txt", content: { text: "x".repeat(270_000) } };
  const body = JSON.stringify(args);
  told.door = { ok: true, json: async () => ({ written: { revision: 1, size: 270_000 } }) };
  sync.start();
  const first = sync.call("file.write", args, "k1");
  home.last.heard.open();
  await settle();
  // The socket has said hello, and nothing else has been said to anyone.
  assert.deepEqual([home.sent.map(({ t }) => t), told.posted], [["hello"], []]);
  home.greet();
  assert.deepEqual(await first, { ok: { written: { revision: 1, size: 270_000 } } });
  const asked = (key: string) => ["/api/v2/call/file.write", body, { "idempotency-key": key }];
  assert.deepEqual(told.posted, [asked("k1")]);

  // The socket is lost, and the next one is not known yet.
  home.last.heard.close();
  const second = sync.call("file.write", args, "k2");
  clock.advance(250);
  home.last.heard.open();
  await settle();
  assert.deepEqual([home.sent.map(({ t }) => t), told.posted.length], [["hello"], 1]);
  home.greet();
  await second;
  // The door is asked once for each, whatever becomes of the socket after.
  home.last.heard.close();
  clock.advance(500);
  home.greet();
  await settle();
  assert.deepEqual(told.posted, [asked("k1"), asked("k2")]);
});

test("a call that waits is made at no door of a home that is another's, or of another session", async () => {
  const args = { body: "x".repeat(FRAME_BYTES) };
  for (const [ready, reason] of [
    [{ catalog: `sha256:${"0".repeat(64)}`, session_id: SESSION }, "mismatch"],
    [{ session_id: OTHER }, "session_changed"],
  ] as const) {
    const { sync, home, clock, told } = wired();
    sync.start();
    home.greet();
    home.last.heard.close();
    const waits = sync.call("message.send", args, "k1");
    clock.advance(250);
    home.last.heard.open();
    home.say({ t: "ready", activation: "act_1", ...BUILT, session_expires: 1, app: "app1", ...ready });
    const outcome = (await waits) as Json;
    assert.deepEqual([outcome.refusal.class, outcome.refusal.reason, told.posted], ["unauthenticated", reason, []], reason);
    sync.stop("done");
  }
});

test("a posted call crosses a socket loss once and ends with the session", async () => {
  for (const session of [SESSION, OTHER]) {
    const { sync, home, told, clock } = wiredWithMalformedCalls("message.send");
    let resolve = (_: unknown) => {};
    const pending = new Promise<unknown>((done) => { resolve = done; });
    told.door = { ok: true, json: () => pending };
    sync.start();
    home.greet();
    const answer = sync.call("message.send", { body: "x".repeat(FRAME_BYTES) }, "k1");
    assert.equal(told.posted.length, 1);

    home.last.heard.close();
    clock.advance(250);
    home.greet("app1", "act_1", session);
    assert.equal(told.posted.length, 1);
    if (session === OTHER) {
      const ended = (await answer) as Json;
      assert.deepEqual([ended.refusal.class, ended.refusal.reason], ["uncertain", "uncertain"]);
    }
    resolve({ sent: { seq: 1 } });
    if (session === SESSION) assert.deepEqual(await answer, { ok: { sent: { seq: 1 } } });
    await settle();
    assert.equal(told.posted.length, 1);
  }
});

test("another run of the home resumes no stream of the last one, and answers the calls that waited", async () => {
  const { sync, home, clock, told } = wired();
  const ended: [string, string][] = [];
  sync.start();
  home.greet();
  // Whoever reads the cards reads them again, from their start.
  const cards = () => void sync.sub("system.cards", {}, { ev() {}, end: (reason) => (ended.push(["cards", reason]), cards()) });
  cards();
  sync.sub("thread.events", { thread: "t" }, { ev() {}, end: (reason) => void ended.push(["thread", reason]) }, 4);
  home.say({ t: "ev", id: 1, seq: 9, data: {} });
  home.say({ t: "ev", id: 2, seq: 41, data: {} });
  const answer = sync.call("message.send", { body: "hi" }, "k1");
  home.last.heard.close();
  clock.advance(250);
  home.greet("app1", "act_2");
  assert.deepEqual(ended, [["cards", "activation_changed"], ["thread", "activation_changed"]]);
  assert.deepEqual(home.sent, [
    { t: "hello", v: 1, resume: "act_1" },
    { t: "sub", id: 4, stream: "system.cards", args: {} },
    { t: "call", id: 3, op: "message.send", args: { body: "hi" }, idem: "k1" },
  ]);
  home.say({ t: "ret", id: 3, ok: 1 });
  assert.deepEqual(await answer, { ok: 1 });
  assert.deepEqual([told.revoked, told.ready.at(-1)?.activation], [[], "act_2"]);

  // The same run resumes: what ended before is over, and what is read now goes on.
  home.say({ t: "ev", id: 4, seq: 3, data: {} });
  home.last.heard.close();
  clock.advance(500);
  home.greet("app1", "act_2");
  assert.deepEqual(home.sent.slice(1), [{ t: "sub", id: 4, stream: "system.cards", args: {}, cursor: 3 }]);
  assert.equal(ended.length, 2);
});

test("waking a disconnected kernel redials immediately and cancels the backoff", () => {
  const { sync, home, clock } = wired();
  sync.start();
  home.greet();
  home.last.heard.close();
  assert.equal(home.sockets.length, 1);
  sync.wake();
  assert.equal(home.sockets.length, 2);
  sync.wake();
  clock.advance(250);
  assert.equal(home.sockets.length, 2);
  sync.stop("done");
  sync.wake();
  assert.equal(home.sockets.length, 2);
});
