// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import type { Card } from "../src/card.ts";
import { CREDIT } from "../src/sync.ts";
import { bridged } from "./bridged.ts";
import { type FakeElement, type Json, SESSION, keeps, opensShare, settle } from "./fakes.ts";

test("what only the kernel may call or read is refused here, and the home hears nothing", async () => {
  const { says, told, sent } = bridged();
  for (const [id, op] of ["vault.intake", "vault.put", "channel.pair", "system.settle", "vault.authorize", "__proto__"].entries()) {
    says({ t: "op", id, op, args: {}, idem: "k" });
  }
  says({ t: "sub", id: 20, stream: "system.cards", args: {}, credit: 8 });
  says({ t: "sub", id: 21, stream: "message.send", args: {}, credit: 8 });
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
  const { says, told, sent } = bridged();
  says({ t: "op", id: 1, op: "canvas.asset", args: { thread: "t", blob: "b" }, idem: "k" });
  says({ t: "op", id: 2, op: "vault.put", args: {}, idem: "k" });
  await settle();
  assert.deepEqual(sent(), []);
  const refusals = (told as Json[]).map(({ id, refusal }) => [id, refusal.class, refusal.reason, refusal.stage]);
  assert.deepEqual(refusals, [[1, "invalid_argument", "use_asset", "surface"], [2, "forbidden", "kernel_only", "surface"]]);
});

test("a stream of the application's ends as its home starts again, and is not resumed", async () => {
  const { says, home, told, sent, clock } = bridged();
  says({ t: "sub", id: 8, stream: "thread.events", args: { thread: "t" }, credit: 4 });
  home.say({ t: "ev", id: 1, seq: 41, data: {} });
  home.last.heard.close();
  clock.advance(250);
  home.greet("app1", "act_2");
  await settle();
  assert.deepEqual((told as Json[]).at(-1), { t: "end", id: 8, reason: "activation_changed" });
  assert.deepEqual(sent(), []);
  // Another stream begins from its start and takes a new request number.
  assert.equal(says({ t: "sub", id: 8, stream: "thread.events", args: {}, credit: 4 }), "number_reused");
  says({ t: "sub", id: 9, stream: "thread.events", args: { thread: "t" }, credit: 4 });
  assert.deepEqual(sent(), [{ t: "sub", id: 2, stream: "thread.events", args: { thread: "t" }, credit: 4 }]);
});

test("what the application may ask is carried, and answered to the one that asked", async () => {
  const { says, bridge, home, told, sent } = bridged();
  says({ t: "op", id: 7, op: "message.send", args: { body: "hi" }, idem: "k1" });
  says({ t: "sub", id: 8, stream: "thread.events", args: { thread: "t" }, credit: 4, cursor: "3" });
  says({ t: "credit", id: 8, n: 2 });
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
  says({ t: "sub", id: 9, stream: "thread.events", args: { thread: "t" }, credit: 4 });
  says({ t: "sub", id: 10, stream: "thread.events", args: { thread: "t" }, credit: 4 });
  says({ t: "unsub", id: 9 });
  bridge.over();
  assert.deepEqual(sent().slice(-2), [
    { t: "unsub", id: 3 },
    { t: "unsub", id: 4 },
  ]);
});

test("malformed messages are refused before the bridge accepts their request number", () => {
  const { says, told, sent } = bridged();
  for (const message of [
    null,
    "op",
    [],
    { t: "op", id: 0, op: "message.send", args: {} },
    { t: "op", id: 1, op: "message.send", args: {} },
    { t: "op", id: 1, op: "message.send", args: {}, idem: "k", confirmation: "card_1" },
    { t: "op", id: -1, op: "message.send", args: {}, idem: "k" },
    { t: "op", id: 1, op: "message.send", args: "<b>", idem: "k" },
    { t: "call", id: 1, op: "message.send", args: {}, idem: "k" },
    { t: "host", id: 1, act: "share_form", arg: { subject: "ent_1" } },
    // A stream always names its credit and names its cursor as decimal text when present.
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
    { t: "credit", id: 9, n: 2 ** 32 },
    { t: "unsub", id: 9, why: "x" },
    { t: "host", id: 1, act: "read_clipboard" },
    { t: "settle", card: "card_1", verdict: "allow_always" },
    { t: "toString" },
  ]) {
    assert.equal(says(message), "malformed");
  }
  assert.deepEqual(told.map((msg) => [msg.id, "refusal" in msg && msg.refusal.reason]), [0, 1, 1, 1, 1, 1, 2, 3, 4, 5, 10, 11, 12, 6, 7, 8, 9, 9, 1].map((id) => [id, "malformed"]));
  assert.deepEqual(sent(), []);

  // A place is the digits of a number a home counts in 64 bits, from the first to the last of them, and is carried as it is. Credit is carried as far as a stream has any.
  says({ t: "sub", id: 1, stream: "thread.events", args: { thread: "t" }, credit: 2 ** 32 - 1, cursor: "0" });
  says({ t: "sub", id: 2, stream: "thread.events", args: { thread: "t" }, credit: 0, cursor: "18446744073709551615" });
  assert.deepEqual(sent().map(({ cursor, credit }) => [cursor, credit]), [["0", CREDIT], ["18446744073709551615", 0]]);
});

test("a malformed envelope and a duplicate cannot answer an in-flight request", async () => {
  const { says, told, sent, home, said } = bridged();
  const call = { t: "op", id: 1, op: "message.send", args: { body: "hi" }, idem: "k1" };
  assert.equal(says(call), undefined);
  assert.equal(says(call), "number_reused");
  assert.equal(says({ ...call, args: [] }), "malformed");
  assert.deepEqual(told, []);
  home.say({ t: "ret", id: sent().at(-1)?.id, ok: { sent: "one" } });
  await settle();
  assert.deepEqual(said, [{ epoch: 1, msg: { t: "ret", id: 1, ok: { sent: "one" } } }]);
});

test("a call's key is what the home takes for one, and nothing else is carried", () => {
  const { says, told, sent } = bridged();
  const good = ["k", "!~", "x".repeat(128)];
  const none = ["", "x".repeat(129), "a b", " k", "k\n", "ké", "k\u007f", 1, null];
  for (const [id, idem] of good.entries()) assert.equal(says({ t: "op", id, op: "message.send", args: { body: "Hi" }, idem }), undefined);
  for (const [at, idem] of none.entries()) assert.equal(says({ t: "op", id: good.length + at, op: "message.send", args: { body: "Hi" }, idem }), "malformed");
  assert.deepEqual(sent().map(({ idem }) => idem), good);
  assert.deepEqual(told.map(({ id }) => id), none.map((_, at) => good.length + at));
  assert.ok(told.every((msg) => "refusal" in msg && msg.refusal.reason === "malformed"));
});

test("the cards that were set aside are asked again at the application's word, and not while its person is asked something", async () => {
  const { says, told, card, aside } = bridged();
  says({ t: "host", id: 1, act: "cards" });
  await settle();
  assert.deepEqual([aside.asked, told], [1, [{ t: "ret", id: 1, ok: { shown: {} } }]]);
  card.waits = true;
  says({ t: "host", id: 2, act: "cards" });
  await settle();
  assert.deepEqual([aside.asked, (told[1] as Json).refusal.reason], [1, "card_open"]);
});

test("no form is opened over a card that waits, whoever asks", async () => {
  const { says, told, forms, card, home } = bridged();
  card.waits = true;
  for (const [id, act] of ["secret_form", "pair_form", "share_form"].entries()) says({ t: "host", id, act });
  await settle();
  assert.equal((forms.dialog as unknown as FakeElement).open, false);
  assert.deepEqual(told.map((message) => { const { id, refusal } = message as Json; return [id, refusal.class, refusal.reason]; }), [0, 1, 2].map((id) => [id, "conflict", "card_open"]));
  card.waits = false;
  says({ t: "host", id: 3, act: "share_form" });
  await opensShare(home);
  assert.equal((forms.dialog as unknown as FakeElement).open, true);
});

test("end of an epoch answers open work once and drops late replies", async () => {
  const { says, bridge, home, told, forms } = bridged();
  says({ t: "op", id: 7, op: "message.send", args: { body: "hi" }, idem: "k1" });
  says({ t: "host", id: 8, act: "secret_form" });
  bridge.over();
  home.say({ t: "ret", id: 1, ok: { sent: { seq: 4 } } });
  (forms.dialog as unknown as FakeElement).close();
  await settle();
  assert.equal(forms.dialog.open, false);
  assert.deepEqual(told.map((message) => { const { id, refusal } = message as Json; return [id, refusal.class, refusal.reason]; }), [[7, "uncertain", "uncertain"], [8, "uncertain", "uncertain"]]);
});

test("the application asks for a form, and learns only how it ended", async () => {
  const { says, told, forms, answer, home } = bridged();
  says({ t: "host", id: 5, act: "secret_form" });
  const dialog = forms.dialog as unknown as FakeElement;
  assert.equal(dialog.open, true);
  assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, "Add a credential");
  dialog.querySelectorAll("button")[0]?.click();
  await settle();
  assert.deepEqual(told, [{ t: "ret", id: 5, ok: { state: "closed" } }]);
  // What was typed is gone with the form.
  assert.deepEqual(dialog.all, []);

  // A browser tells of a close later: a form opened in between is not the one that closed.
  says({ t: "host", id: 9, act: "pair_form" });
  await answer({ ok: { entries: { entries: [], more: false } } });
  dialog.dispatch("close");
  await settle();
  assert.deepEqual([told.length, dialog.querySelectorAll("h2")[0]?.textContent], [1, "Connect a chat"]);
  dialog.close();
  await settle();
  assert.deepEqual(told.splice(1), [{ t: "ret", id: 9, ok: { state: "closed" } }]);

  // The application opens the share form and fills in nothing of it.
  says({ t: "host", id: 10, act: "share_form" });
  await opensShare(home);
  assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, "Share a credential");
  assert.deepEqual(dialog.querySelectorAll("select").map((field) => field.value), ["", "person", ""]);
  dialog.close();
  await settle();
  assert.deepEqual(told.at(-1), { t: "ret", id: 10, ok: { state: "closed" } });
});

test("an application's call that waits for a card is kept, and made again with the card once it is signed", async () => {
  const { says, home, told, sent, confirmations, store } = bridged();
  const CARD = "card_01a09fee-045b-770b-b745-a62792bb8798";
  confirmations.hearing();
  says({ t: "op", id: 7, op: "pairing.remove", args: { device: "key-1" }, idem: "k1" });
  await settle();
  assert.deepEqual(sent().map(({ t, op, args, idem }) => [t, op, args, idem]), [["call", "pairing.remove", { device: "key-1" }, "k1"]]);
  home.say({ t: "ret", id: sent()[0]?.id, refusal: { class: "confirmation_required", reason: "confirmation_required", message: "Confirm this change first.", stage: "fresh", card: CARD } });
  await settle();
  // The bridge keeps the request open while the trusted card waits.
  assert.deepEqual(told, []);
  assert.deepEqual(JSON.parse(store.getItem("cyfr.waiting") ?? "{}"), { [CARD]: { op: "pairing.remove", args: { device: "key-1" }, idem: "k1", session_id: SESSION, from: "app1" } });
  assert.equal(keeps(store, CARD), true);

  // A settled card on the trusted stream repeats the call under the same key.
  confirmations.heard({ card: CARD, revision: 0, kind: "fresh_confirmation", state: "settled", title: "Remove device", facts: [], verdicts: ["cancel", "sign"], verdict: "sign" });
  await settle();
  const again = sent().at(-1) as Json;
  assert.deepEqual([again.op, again.args, again.idem, again.confirmation], ["pairing.remove", { device: "key-1" }, "k1", CARD]);
  home.say({ t: "ret", id: again.id, ok: { removed: { device: "key-1" } } });
  await settle();
  assert.deepEqual(told, [{ t: "ret", id: 7, ok: { removed: { device: "key-1" } } }]);
  assert.equal(store.getItem("cyfr.waiting"), "{}");
});

/** The card of the application's call in these tests, and the one that is asked in its place. */
const [FIRST, NEXT] = ["card_01a09fee-045b-770b-b745-a62792bb8798", "card_01a09fee-045b-770b-b745-a62792bb8799"];
const waitsFor = (card: string) => ({ refusal: { class: "confirmation_required", reason: "confirmation_required", message: "Confirm this change first.", stage: "fresh", card } });
const ends = (card: string, state: Card["state"], verdict?: string) => ({ card, revision: 0, kind: "fresh_confirmation", state, title: "Remove device", facts: [], verdicts: ["cancel", "sign"], ...(verdict ? { verdict } : {}) }) as Card;

test("an application's call that is answered with another card once the first was signed waits for that one, and is answered once", async () => {
  for (const [ended, verdict] of [["settled", "sign"], ["settled", "cancel"], ["withdrawn", undefined]] as const) {
    const { says, told, sent, answer, confirmations } = bridged();
    confirmations.hearing();
    says({ t: "op", id: 7, op: "pairing.remove", args: { device: "key-1" }, idem: "k1" });
    await answer(waitsFor(FIRST));
    confirmations.heard(ends(FIRST, "settled", "sign"));
    await settle();
    await answer(waitsFor(NEXT));
    assert.deepEqual([told, confirmations.holds(FIRST), confirmations.holds(NEXT), confirmations.isAgain(NEXT)], [[], false, true, true]);
    confirmations.heard(ends(NEXT, ended, verdict));
    await settle();
    if (verdict === "sign") {
      await answer({ ok: { removed: { device: "key-1" } } });
      assert.deepEqual(told, [{ t: "ret", id: 7, ok: { removed: { device: "key-1" } } }]);
    } else assert.deepEqual(told, [{ t: "ret", id: 7, ...waitsFor(NEXT) }]);
    assert.equal(confirmations.holds(NEXT), false);
    const named = verdict === "sign" ? [undefined, FIRST, NEXT] : [undefined, FIRST];
    assert.deepEqual(sent().map(({ op, args, idem, confirmation }) => [op, args, idem, confirmation]), named.map((card) => ["pairing.remove", { device: "key-1" }, "k1", card]));
  }
});

test("another card that is over before the call it is of is answered is not waited for", async () => {
  const { says, told, sent, answer, confirmations } = bridged();
  confirmations.hearing();
  says({ t: "op", id: 7, op: "pairing.remove", args: { device: "key-1" }, idem: "k1" });
  await answer(waitsFor(FIRST));
  confirmations.heard(ends(FIRST, "settled", "sign"));
  await settle();
  confirmations.heard(ends(NEXT, "open"));
  confirmations.heard(ends(NEXT, "expired"));
  await answer(waitsFor(NEXT));
  assert.deepEqual([told, sent().length, confirmations.holds(NEXT)], [[{ t: "ret", id: 7, ...waitsFor(NEXT) }], 2, false]);
});

test("a retired application's call that is answered with another card is kept under neither", async () => {
  const { bridge, says, answer, sent, confirmations, store } = bridged();
  confirmations.hearing();
  says({ t: "op", id: 7, op: "pairing.remove", args: { device: "key-1" }, idem: "k1" });
  await answer(waitsFor(FIRST));
  confirmations.heard(ends(FIRST, "settled", "sign"));
  await settle();
  bridge.over();
  await answer(waitsFor(NEXT));
  assert.deepEqual([store.getItem("cyfr.waiting"), sent().length], ["{}", 2]);
});

test("the kernel's call for a one-time answer is never repeated, and a keyed application call is", async () => {
  const { says, home, told, clock, confirmations } = bridged();
  const invited = confirmations.call("invitation.create", { label: "Sam" }, "k1");
  says({ t: "op", id: 1, op: "message.send", args: { body: "hi" }, idem: "k2" });
  const calls = () => home.sent.filter(({ t }) => t === "call").map(({ op, idem }) => [op, idem]);
  assert.deepEqual(calls(), [["invitation.create", "k1"], ["message.send", "k2"]]);

  home.last.heard.close();
  clock.advance(250);
  home.greet();
  assert.deepEqual(calls(), [["message.send", "k2"]]);
  const lost = (await invited) as Json;
  assert.deepEqual([lost.refusal.class, lost.refusal.reason], ["uncertain", "uncertain"]);
  assert.deepEqual(told, []);
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { sent: {} } });
  await settle();
  assert.deepEqual(told, [{ t: "ret", id: 1, ok: { sent: {} } }]);
});

test("a confirmation of the retired application cannot repeat its call", async () => {
  const card = "card_01a09fee-045b-770b-b745-a62792bb8798";
  const refusal = { class: "confirmation_required", reason: "confirmation_required", message: "Confirm this change first.", stage: "fresh", card };
  for (const arrived of [true, false]) {
    const { bridge, says, sent, answer, told, confirmations, store } = bridged();
    confirmations.hearing();
    says({ t: "op", id: 1, op: "pairing.remove", args: { device: "key-1" }, idem: "k1" });
    if (arrived) await answer({ refusal });
    assert.equal(keeps(store, card), arrived);
    bridge.over();
    if (!arrived) await answer({ refusal });
    assert.equal(keeps(store, card), false);
    confirmations.heard({ card, revision: 0, kind: "fresh_confirmation", state: "settled", title: "Remove device", facts: [], verdicts: ["cancel", "sign"], verdict: "sign" });
    await settle();
    assert.deepEqual(sent().map(({ idem }) => idem), ["k1"]);
    assert.deepEqual(told.map((message) => (message as Json).refusal.reason), ["uncertain"]);
  }
});
