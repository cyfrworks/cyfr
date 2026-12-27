// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import { gather } from "../src/allow.ts";
import { CREDIT } from "../src/sync.ts";
import { bridged } from "./bridged.ts";
import { type FakeElement, type Json, settle } from "./fakes.ts";

const FRAME = "frm_01a09fee-045b-770b-b745-a62792bb8798";

test("what only the kernel may call or read is refused here, and the home hears nothing", async () => {
  const { bridge, told, sent } = bridged();
  for (const [id, op] of ["vault.intake", "vault.put", "channel.pair", "system.settle", "vault.authorize", "__proto__"].entries()) {
    bridge.heard({ t: "op", id, op, args: {}, idem: "k" });
  }
  bridge.heard({ t: "sub", id: 20, stream: "system.cards", args: {}, credit: 8 });
  bridge.heard({ t: "sub", id: 21, stream: "message.send", args: {}, credit: 8 });
  await settle();

  assert.deepEqual(sent(), []);
  const refusals = told.filter((message) => message.t === "ret") as Json[];
  assert.equal(refusals.length, 6);
  for (const { refusal } of refusals) assert.deepEqual([refusal.class, refusal.reason, refusal.stage], ["forbidden", "kernel_only", "surface"]);
  assert.deepEqual(told.filter((message) => message.t !== "ret"), [
    { t: "end", id: 20, reason: "refused" },
    { t: "end", id: 21, reason: "refused" },
  ]);
});

test("what the home takes at HTTP's door alone is asked for as what it is, and never carried over the socket", async () => {
  gather([{ operations: ["canvas.asset"], http: ["canvas.asset"] }]);
  const { bridge, told, sent } = bridged();
  bridge.heard({ t: "op", id: 1, op: "canvas.asset", args: { thread: "t", blob: "b" }, idem: "k" });
  bridge.heard({ t: "op", id: 2, op: "vault.put", args: {}, idem: "k" });
  await settle();
  assert.deepEqual(sent(), []);
  const refusals = (told as Json[]).map(({ id, refusal }) => [id, refusal.class, refusal.reason, refusal.stage]);
  assert.deepEqual(refusals, [[1, "invalid_argument", "use_asset", "surface"], [2, "forbidden", "kernel_only", "surface"]]);
});

test("a stream of the application's ends as its home starts again, and is not resumed", async () => {
  const { bridge, home, told, sent, clock } = bridged();
  bridge.heard({ t: "sub", id: 8, stream: "thread.events", args: { thread: "t" }, credit: 4 });
  home.say({ t: "ev", id: 1, seq: 41, data: {} });
  home.last.heard.close();
  clock.advance(250);
  home.greet("app1", "act_2");
  await settle();
  assert.deepEqual((told as Json[]).at(-1), { t: "end", id: 8, reason: "activation_changed" });
  assert.deepEqual(sent(), []);
  // Its number is the application's to give again, for the stream from its start.
  bridge.heard({ t: "sub", id: 8, stream: "thread.events", args: { thread: "t" }, credit: 4 });
  assert.deepEqual(sent(), [{ t: "sub", id: 2, stream: "thread.events", args: { thread: "t" }, credit: 4 }]);
});

test("what the application may ask is carried, and answered to the one that asked", async () => {
  const { bridge, home, told, sent } = bridged();
  bridge.heard({ t: "op", id: 7, op: "message.send", args: { body: "hi" }, idem: "k1" });
  bridge.heard({ t: "sub", id: 8, stream: "thread.events", args: { thread: "t" }, credit: 4, cursor: "3" });
  bridge.heard({ t: "credit", id: 8, n: 2 });
  assert.deepEqual(sent(), [
    { t: "call", id: 1, op: "message.send", args: { body: "hi" }, idem: "k1" },
    { t: "sub", id: 2, stream: "thread.events", args: { thread: "t" }, cursor: "3", credit: 4 },
    { t: "credit", id: 2, n: 2 },
  ]);

  home.say({ t: "ret", id: 1, ok: { sent: { seq: 4 } } });
  home.say({ t: "ev", id: 2, seq: 4, data: { turn: { id: "x", state: "working" } } });
  home.say({ t: "end", id: 2, reason: "gap" });
  await settle();
  assert.deepEqual(told, [
    // A place goes to the application as text, which is how it hands one back as a cursor.
    { t: "ev", id: 8, seq: "4", data: { turn: { id: "x", state: "working" } } },
    { t: "end", id: 8, reason: "gap" },
    { t: "ret", id: 7, ok: { sent: { seq: 4 } } },
  ]);

  // Its streams end with it.
  bridge.heard({ t: "sub", id: 9, stream: "thread.events", args: { thread: "t" }, credit: 4 });
  bridge.heard({ t: "sub", id: 10, stream: "thread.events", args: { thread: "t" }, credit: 4 });
  bridge.heard({ t: "unsub", id: 9 });
  bridge.end();
  assert.deepEqual(sent().slice(-2), [
    { t: "unsub", id: 3 },
    { t: "unsub", id: 4 },
  ]);
});

test("a message that is none of the application's is never carried, and one that names a call is refused", async () => {
  const { bridge, told, sent } = bridged();
  for (const message of [
    null,
    "op",
    [],
    { t: "op", id: 1, op: "message.send", args: {} },
    { t: "op", id: 1, op: "message.send", args: {}, idem: "k", confirmation: "card_1" },
    { t: "op", id: -1, op: "message.send", args: {}, idem: "k" },
    { t: "op", id: 1, op: "message.send", args: "<b>", idem: "k" },
    { t: "call", id: 1, op: "message.send", args: {}, idem: "k" },
    { t: "host", id: 1, act: "share_form", arg: { subject: "ent_1" } },
    // A stream that is none ends, so nobody waits to read it: no credit, a cursor that is no place, credit past what a home counts.
    { t: "sub", id: 2, stream: "thread.events", args: {} },
    { t: "sub", id: 3, stream: "thread.events", args: {}, credit: 4, cursor: "last" },
    { t: "sub", id: 4, stream: "thread.events", args: {}, credit: 4, cursor: "012" },
    { t: "sub", id: 5, stream: "thread.events", args: {}, credit: 4, cursor: 12 },
    { t: "sub", id: 10, stream: "thread.events", args: {}, credit: 4, cursor: "18446744073709551616" },
    { t: "sub", id: 11, stream: "thread.events", args: {}, credit: 4, cursor: "99999999999999999999" },
    { t: "sub", id: 12, stream: "thread.events", args: {}, credit: 4, cursor: "-1" },
    { t: "sub", id: 6, stream: "thread.events", args: {}, credit: 2 ** 32 },
    { t: "sub", id: 7, stream: "thread.events", args: { n: 10n }, credit: 4 },
    { t: "sub", id: 8, stream: "thread.events", args: { half: "\ud83d" }, credit: 4 },
    // These number a stream, and wait for no answer.
    { t: "credit", id: 9, n: 2 ** 32 },
    { t: "unsub", id: 9, why: "x" },
    { t: "place_frame", frame_id: FRAME, rect: { x: 0, y: 0, width: "9", height: 9 }, visible: true },
    { t: "close_frame", frame_id: "../" },
    { t: "host", id: 1, act: "read_clipboard" },
    { t: "settle", card: "card_1", verdict: "allow_always" },
    { t: "toString" },
  ]) {
    bridge.heard(message);
  }
  await settle();
  // Each call among them is told so, and each stream ended: nothing waits for an answer that never comes.
  const rets = told.filter((message) => message.t === "ret") as Json[];
  assert.deepEqual(rets.map(({ id, refusal }) => [id, refusal.class, refusal.reason, refusal.stage]), Array(6).fill([1, "invalid_argument", "malformed", "surface"]));
  assert.deepEqual(told.filter((message) => message.t !== "ret"), [2, 3, 4, 5, 10, 11, 12, 6, 7, 8].map((id) => ({ t: "end", id, reason: "refused" })));
  assert.deepEqual(sent(), []);

  // A place is the digits of a number a home counts in 64 bits, from the first to the last of them, and is carried as it is. Credit is carried as far as a stream has any.
  bridge.heard({ t: "sub", id: 20, stream: "thread.events", args: { thread: "t" }, credit: 2 ** 32 - 1, cursor: "0" });
  bridge.heard({ t: "sub", id: 21, stream: "thread.events", args: { thread: "t" }, credit: 0, cursor: "18446744073709551615" });
  assert.deepEqual(sent().map(({ cursor, credit }) => [cursor, credit]), [["0", CREDIT], ["18446744073709551615", 0]]);
});

test("a call's key is what the home takes for one, and nothing else is carried", async () => {
  const { bridge, told, sent } = bridged();
  const good = ["k", "!~", "x".repeat(128)];
  const none = ["", "x".repeat(129), "a b", " k", "k\n", "ké", "k\u007f", 1, null];
  for (const [id, idem] of [...good, ...none].entries()) bridge.heard({ t: "op", id, op: "message.send", args: {}, idem });
  await settle();
  assert.deepEqual(sent().map(({ idem }) => idem), good);
  assert.deepEqual(told.map((message) => [(message as Json).id, (message as Json).refusal.reason]), none.map((_, at) => [good.length + at, "malformed"]));
});

test("no form is opened over a card that waits, whoever asks", async () => {
  const { bridge, told, forms, card } = bridged();
  card.waits = true;
  for (const [id, act] of ["secret_form", "pair_form", "share_form"].entries()) bridge.heard({ t: "host", id, act });
  await settle();
  assert.equal((forms.dialog as unknown as FakeElement).open, false);
  assert.deepEqual(told.map((message) => { const { id, refusal } = message as Json; return [id, refusal.class, refusal.reason]; }), [0, 1, 2].map((id) => [id, "conflict", "card_open"]));
  card.waits = false;
  bridge.heard({ t: "host", id: 3, act: "share_form" });
  assert.equal((forms.dialog as unknown as FakeElement).open, true);
});

test("a frame the home opens for an application that is gone is ended there, and never made here", async () => {
  const { bridge, home, told, sent, stage } = bridged();
  bridge.heard({ t: "open_frame", id: 3, entry: "t:local.weather-lookup", binding: "tincture" });
  bridge.end();
  home.say({ t: "ret", id: 1, ok: { opened: { frame: FRAME, entry: "t:local.weather-lookup:0.5.0", path: `/_t/${FRAME}/index.html`, title: "Weather Lookup" } } });
  await settle();
  assert.deepEqual([(stage as unknown as FakeElement).elements, told], [[], []]);
  assert.deepEqual(sent().at(-1), { t: "frame", frame_id: FRAME, msg: { t: "close" } });
});

test("an application that was replaced is told nothing more, whatever it had asked", async () => {
  const { bridge, home, told, forms } = bridged();
  bridge.heard({ t: "op", id: 7, op: "message.send", args: { body: "hi" }, idem: "k1" });
  bridge.heard({ t: "host", id: 8, act: "secret_form" });
  bridge.end();
  home.say({ t: "ret", id: 1, ok: { sent: { seq: 4 } } });
  (forms.dialog as unknown as FakeElement).close();
  await settle();
  assert.deepEqual(told, []);
});

test("a tincture opens in a frame of the kernel's, at the page the home named", async () => {
  const { bridge, home, told, sent, stage } = bridged();
  bridge.heard({ t: "open_frame", id: 3, entry: "t:local.weather-lookup", binding: "tincture" });
  assert.deepEqual(sent()[0]?.op, "frame.open");
  home.say({ t: "ret", id: 1, ok: { opened: { frame: FRAME, entry: "t:local.weather-lookup:0.5.0", path: `/_t/${FRAME}/index.html`, title: "Weather Lookup" } } });
  await settle();
  assert.deepEqual(told, [{ t: "ret", id: 3, ok: { frame_id: FRAME, entry: "t:local.weather-lookup:0.5.0", title: "Weather Lookup" } }]);
  const [frame] = (stage as unknown as FakeElement).elements;
  assert.deepEqual([frame?.getAttribute("sandbox"), frame?.getAttribute("allow"), frame?.getAttribute("src")], ["allow-scripts", "", `/_t/${FRAME}/index.html`]);

  // A page that is not that frame's own is not opened.
  bridge.heard({ t: "open_frame", id: 4, entry: "t:local.weather-lookup", binding: "tincture" });
  home.say({ t: "ret", id: 2, ok: { opened: { frame: FRAME.replace("8798", "8799"), entry: "e", path: "/account/sign", title: "" } } });
  await settle();
  assert.equal((told.at(-1) as Json).refusal.class, "corrupt");
  assert.equal((stage as unknown as FakeElement).elements.length, 1);

  // One bound to a thread, the person's own or a shared one, is asked of the home, which says whether it opens. A binding that is none is not.
  const asked = sent().length;
  bridge.heard({ t: "open_frame", id: 5, entry: "t:local.canvas", binding: { thread: "thr_01a09fee-045b-770b-b745-a62792bb8798" } });
  bridge.heard({ t: "open_frame", id: 9, entry: "t:local.canvas", binding: { shared: "sth_01a09fee-045b-770b-b745-a62792bb8798" } });
  bridge.heard({ t: "open_frame", id: 6, entry: "t:local.canvas" });
  bridge.heard({ t: "open_frame", id: 7, entry: "t:local.canvas", binding: { thread: "thr_01a09fee-045b-770b-b745-a62792bb8798", shared: "sth_01a09fee-045b-770b-b745-a62792bb8798" } });
  // A thread is named as the kind it is, whole.
  bridge.heard({ t: "open_frame", id: 10, entry: "t:local.canvas", binding: { thread: "sth_01a09fee-045b-770b-b745-a62792bb8798" } });
  bridge.heard({ t: "open_frame", id: 11, entry: "t:local.canvas", binding: { shared: "thr_01a09fee-045b-770b-b745-a62792bb8798" } });
  bridge.heard({ t: "open_frame", id: 12, entry: "t:local.canvas", binding: { thread: "thr_1" } });
  bridge.heard({ t: "open_frame", id: 8, entry: "t:local.canvas", binding: "thread" });
  bridge.heard({ t: "open_frame", id: 13, entry: "t:local.canvas", binding: { thread: ["thr_01a09fee-045b-770b-b745-a62792bb8798"] } });
  assert.deepEqual(sent().slice(asked).map(({ op, args }) => [op, args]), [
    ["frame.open", { entry: "t:local.canvas", thread: "thr_01a09fee-045b-770b-b745-a62792bb8798" }],
    ["frame.open", { entry: "t:local.canvas", thread: "sth_01a09fee-045b-770b-b745-a62792bb8798" }],
  ]);
  for (const { id } of sent().slice(asked)) home.say({ t: "ret", id, refusal: { class: "unavailable", reason: "not_offered", message: "Not here yet.", stage: "handler" } });
  await settle();
  assert.deepEqual(told.slice(2).map((message) => [(message as Json).id, (message as Json).refusal.reason]).sort(), [[10, "malformed"], [11, "malformed"], [12, "malformed"], [13, "malformed"], [5, "not_offered"], [6, "malformed"], [7, "malformed"], [8, "malformed"], [9, "not_offered"]]);

  bridge.heard({ t: "place_frame", frame_id: FRAME, rect: { x: 10, y: 20, width: 300, height: 200 }, visible: true });
  bridge.heard({ t: "close_frame", frame_id: FRAME });
  assert.equal((stage as unknown as FakeElement).elements.length, 0);
  assert.deepEqual(sent().at(-1), { t: "frame", frame_id: FRAME, msg: { t: "close" } });
});

test("a tincture is opened on what the application names, which the home says is its subject", async () => {
  const { bridge, home, told, sent, stage } = bridged();
  const thread = "thr_01a09fee-045b-770b-b745-a62792bb8798";
  const subjects = [["run", "run_01a09fee-045b-770b-b745-a62792bb8798"], ["thread", thread], ["schedule", "sch_01a09fee-045b-770b-b745-a62792bb8798"], ["entry", "t:local.today"], ["file", "trips/lisbon.png"]].map(([kind, id]) => ({ kind, id }));
  const ask = (id: number, subject: unknown) => bridge.heard({ t: "open_frame", id, entry: "t:local.canvas", binding: { thread }, subject });
  for (const [id, subject] of subjects.entries()) ask(id, subject);
  assert.deepEqual(sent().map(({ op, args }) => [op, args]), subjects.map((subject) => ["frame.open", { entry: "t:local.canvas", thread, subject }]));

  // The page is told the home's word of its subject, and not the application's.
  const path = `/_t/${FRAME}/index.html`;
  const homes = { kind: "file", id: "data/trips/lisbon.png" };
  home.say({ t: "ret", id: sent()[4]?.id, ok: { opened: { frame: FRAME, entry: "t:local.canvas:0.5.0", path, title: "Canvas", subject: homes } } });
  // One it does not open is refused in its words, and no frame is made.
  home.say({ t: "ret", id: sent()[0]?.id, refusal: { class: "not_found", reason: "no_such_run", message: "There is no such run.", stage: "handler" } });
  await settle();
  const frames = (stage as unknown as FakeElement).elements;
  frames[0]?.dispatch("load");
  assert.deepEqual([frames.length, (frames[0]?.posted[0]?.data as Json).subject], [1, homes]);
  assert.deepEqual(told.map((message) => [(message as Json).id, (message as Json).refusal?.reason]), [[4, undefined], [0, "no_such_run"]]);

  // What is no subject reaches no home.
  const before = sent().length;
  const none = [null, "run", {}, [], { kind: "run" }, { id: thread }, { kind: "person", id: "ada" }, { kind: "file", id: "" }, { kind: "file", id: 7 }, { kind: "file", id: "x".repeat(4097) }, { kind: "file", id: "a", more: 1 }];
  told.length = 0;
  for (const [id, subject] of none.entries()) ask(id + 10, subject);
  await settle();
  assert.equal(sent().length, before);
  assert.deepEqual(told.map((message) => [(message as Json).id, (message as Json).refusal.reason]), none.map((_, id) => [id + 10, "malformed"]));
  bridge.heard({ t: "close_frame", frame_id: FRAME });
});

test("the application asks for a form, and learns only how it ended", async () => {
  const { bridge, told, forms, answer } = bridged();
  bridge.heard({ t: "host", id: 5, act: "secret_form" });
  const dialog = forms.dialog as unknown as FakeElement;
  assert.equal(dialog.open, true);
  assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, "Add a credential");
  dialog.querySelectorAll("button")[0]?.click();
  await settle();
  assert.deepEqual(told, [{ t: "ret", id: 5, ok: { state: "closed" } }]);
  // What was typed is gone with the form.
  assert.deepEqual(dialog.all, []);

  // A browser tells of a close later: a form opened in between is not the one that closed.
  bridge.heard({ t: "host", id: 9, act: "pair_form" });
  await answer({ ok: { entries: { entries: [], more: false } } });
  dialog.dispatch("close");
  await settle();
  assert.deepEqual([told.length, dialog.querySelectorAll("h2")[0]?.textContent], [1, "Pair a chat"]);
  dialog.close();
  await settle();
  assert.deepEqual(told.splice(1), [{ t: "ret", id: 9, ok: { state: "closed" } }]);

  // The application opens the share form and fills in nothing of it.
  bridge.heard({ t: "host", id: 6, act: "share_form" });
  assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, "Share");
  assert.deepEqual(dialog.querySelectorAll("input").map((field) => field.value), ["", ""]);
  dialog.close();
  await settle();
  assert.deepEqual(told.at(-1), { t: "ret", id: 6, ok: { state: "closed" } });
});

test("an application's call that waits for a card is kept, and made again with the card once it is signed", async () => {
  const { bridge, home, told, sent, confirmations, store } = bridged();
  const CARD = "card_01a09fee-045b-770b-b745-a62792bb8798";
  bridge.heard({ t: "op", id: 7, op: "pairing.remove", args: { device: "key-1" }, idem: "k1" });
  await settle();
  assert.deepEqual(sent().map(({ t, op, args, idem }) => [t, op, args, idem]), [["call", "pairing.remove", { device: "key-1" }, "k1"]]);
  home.say({ t: "ret", id: sent()[0]?.id, refusal: { class: "confirmation_required", reason: "confirmation_required", message: "Confirm this change first.", stage: "fresh", card: CARD } });
  await settle();
  // The application is told that it waits, and the kernel holds the very call under the card that asks for it.
  assert.deepEqual(told.map((message) => (message as Json).refusal?.class), ["confirmation_required"]);
  assert.deepEqual(JSON.parse(store.getItem("cyfr.waiting") ?? "{}"), { [CARD]: { op: "pairing.remove", args: { device: "key-1" }, idem: "k1" } });
  assert.equal(confirmations.holds(CARD), true);

  // Signed, the card is settled and the same call is made once more, naming it.
  const signed = confirmations.signed(CARD, 0, "signed-by-the-account");
  await settle();
  assert.deepEqual(sent().at(-1)?.op, "system.settle");
  home.say({ t: "ret", id: sent().at(-1)?.id, ok: { settled: {} } });
  await settle();
  const again = sent().at(-1) as Json;
  assert.deepEqual([again.op, again.args, again.idem, again.confirmation], ["pairing.remove", { device: "key-1" }, "k1", CARD]);
  home.say({ t: "ret", id: again.id, ok: { removed: { device: "key-1" } } });
  assert.deepEqual((await signed).outcome, { ok: { removed: { device: "key-1" } } });
  assert.equal(store.getItem("cyfr.waiting"), "{}");
});

test("a call the home answers once is sent once for an application too, whatever a list lets through", async () => {
  // No list forwards one: the catalog keeps each to the kernel. Were a list ever to, its answer is still asked for once.
  gather([{ operations: ["invitation.create"] }]);
  const { bridge, home, told, clock } = bridged();
  const calls = () => home.sockets.flatMap(({ sent }) => sent.filter(({ t }) => t === "call").map(({ op, idem }) => [op, idem]));
  bridge.heard({ t: "op", id: 1, op: "invitation.create", args: { label: "Sam" }, idem: "k1" });
  bridge.heard({ t: "op", id: 2, op: "message.send", args: { body: "hi" }, idem: "k2" });
  await settle();
  assert.deepEqual(calls(), [["invitation.create", "k1"], ["message.send", "k2"]]);

  // The socket drops before either is answered, and comes back.
  home.last.heard.close();
  await settle();
  clock.advance(250);
  home.greet();
  await settle();
  // What may be asked again is, under its key. What is answered once is not: it may have been made.
  assert.deepEqual(calls(), [["invitation.create", "k1"], ["message.send", "k2"], ["message.send", "k2"]]);
  const lost = told.find((message) => (message as Json).id === 1) as Json;
  assert.deepEqual([lost.refusal.class, lost.refusal.reason], ["uncertain", "answer_lost"]);
  assert.equal(told.some((message) => (message as Json).id === 2), false);
});
