// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { type Card, GUARD_MS, SystemLayer, readCard } from "../src/cards.ts";
import { Confirmations } from "../src/confirm.ts";
import { type FakeElement, FakeStore, type Json, fakeDocument, settle, wired } from "./fakes.ts";

const vectors = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/rejection.json", import.meta.url), "utf8"));
const CARD = vectors.confirm.card as string;

const line: Card = {
  card: "card_01a09fee-045c-770b-b745-a62792bb8799",
  revision: 1,
  kind: "line",
  state: "open",
  title: "Send your OpenAI key?",
  sentence: "Your Aqua asks a model to answer.",
  facts: [
    { label: "To", value: "https://api.openai.com/v1/chat/completions", untrusted: false },
    { label: "Said", value: '<img src=x onerror="alert(1)">', untrusted: true },
  ],
  verdicts: ["allow_always", "allow_once", "deny"],
};
const fresh: Card = {
  card: CARD,
  revision: 3,
  kind: "fresh_confirmation",
  state: "open",
  title: "Store this credential",
  facts: [{ label: "Name", value: "OpenAI", untrusted: false }],
  verdicts: ["cancel", "sign"],
  signing: "eyJwdXJwb3NlIjoiY29uZmlybSJ9",
};

/** The System Layer over a fake home, as the kernel document wires it. */
function layered() {
  const document = fakeDocument();
  const { sync, home } = wired();
  sync.start();
  home.greet();
  const store = new FakeStore();
  const left: string[] = [];
  const states: [boolean, number][] = [];
  let now = 1000;
  const confirmations = new Confirmations(sync, store, "https://accounts.example", (url) => void left.push(url));
  const layer = new SystemLayer({
    settle: (card, verdict) => confirmations.settle(card, verdict),
    sign: (card) => confirmations.leave({ kind: "confirm", card: card.card, revision: card.revision }, card.signing ?? ""),
    state: (open, waiting) => void states.push([open, waiting]),
    now: () => now,
  });
  const dialog = layer.dialog as unknown as FakeElement;
  const button = (label: string) => dialog.querySelectorAll("button").find((made) => made.textContent === label) as FakeElement;
  return { layer, dialog, button, home, store, left, states, confirmations, sync, document, wait: (ms: number) => void (now += ms) };
}

test("a card is shown as the home stored it, in plain text, with the answers it offers", () => {
  const { layer, dialog, document } = layered();
  layer.take(line);
  assert.equal(dialog.open, true);
  assert.deepEqual([dialog.getAttribute("aria-labelledby"), dialog.getAttribute("aria-describedby")], ["card-title", "card-sentence"]);
  const [title, sentence, facts, , answers] = dialog.elements as [FakeElement, FakeElement, FakeElement, FakeElement, FakeElement];
  assert.deepEqual([title.getAttribute("id"), title.textContent], ["card-title", "Send your OpenAI key?"]);
  assert.deepEqual([sentence.getAttribute("id"), sentence.textContent], ["card-sentence", "Your Aqua asks a model to answer."]);

  // What an outsider wrote is one text node: never markup, and marked as theirs.
  const said = facts.elements[3] as FakeElement;
  assert.deepEqual(said.children, ['<img src=x onerror="alert(1)">']);
  assert.equal(said.getAttribute("class"), "untrusted");
  assert.equal(facts.elements[1]?.getAttribute("class"), null);
  assert.equal(dialog.all.some(({ tagName }) => tagName === "img"), false);

  // The safe answer is first and has the focus.
  assert.deepEqual(answers.elements.map((made) => made.textContent), ["Deny", "Always allow", "Allow once"]);
  assert.equal(document.activeElement, answers.elements[0]);
});

test("only an answer closes a card, and Tab stays among its answers", () => {
  const { layer, dialog, document } = layered();
  layer.take(line);
  assert.equal(dialog.dispatch("cancel").defaultPrevented, true);
  const [deny, always, once] = dialog.querySelectorAll("button") as [FakeElement, FakeElement, FakeElement];
  assert.equal(dialog.dispatch("keydown", { key: "Tab", shiftKey: true }).defaultPrevented, true);
  assert.equal(document.activeElement, once);
  dialog.dispatch("keydown", { key: "Tab", shiftKey: false });
  assert.equal(document.activeElement, deny);
  dialog.dispatch("keydown", { key: "Tab", shiftKey: false });
  assert.equal(document.activeElement, always);
  assert.equal(dialog.dispatch("keydown", { key: "Enter" }).defaultPrevented, false);
});

test("an approving answer takes no click for 400 ms, and a line is settled by the kernel itself", async () => {
  const { layer, dialog, button, home, states, wait } = layered();
  layer.take(line);
  const asked = () => home.sent.filter(({ t }) => t === "call");
  button("Allow once").click();
  wait(GUARD_MS - 1);
  button("Always allow").click();
  assert.deepEqual(asked(), []);

  wait(1);
  button("Allow once").click();
  button("Allow once").click();
  const [settle1, ...more] = asked();
  assert.deepEqual(more, []);
  assert.deepEqual([settle1?.op, settle1?.args], ["system.settle", { card: line.card, revision: 1, verdict: "allow_once" }]);
  assert.equal(typeof settle1?.idem, "string");

  home.say({ t: "ret", id: settle1?.id, ok: { settled: { card: line.card, revision: 1, verdict: "allow_once" } } });
  await settle();
  assert.equal(dialog.open, false);
  assert.deepEqual(states, [[true, 0], [false, 0]]);
});

test("a safe answer is taken at once, and a refusal is said in the home's own words", async () => {
  const { layer, dialog, button, home } = layered();
  layer.take(line);
  button("Deny").click();
  const call = home.sent.at(-1) as Json;
  assert.deepEqual(call.args, { card: line.card, revision: 1, verdict: "deny" });
  home.say({ t: "ret", id: call.id, refusal: vectors.rejections[1].rejection });
  await settle();
  assert.equal(dialog.open, true);
  assert.equal(dialog.querySelectorAll("p")[1]?.textContent, "Someone changed this since you read it.");
  // It may be answered again.
  button("Deny").click();
  assert.equal(home.sent.filter(({ t }) => t === "call").length, 2);
});

test("cards are asked one at a time in the stream's order, and one that ended is no longer asked", () => {
  const { layer, dialog, states, wait, button, home } = layered();
  layer.take(line);
  layer.take(fresh);
  assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, line.title);
  assert.deepEqual(states.at(-1), [true, 1]);

  // A card behind the one shown does not arm the one shown anew.
  wait(GUARD_MS);
  layer.take({ ...fresh, revision: 4 });
  button("Allow once").click();
  assert.equal(home.sent.at(-1)?.args.verdict, "allow_once");

  layer.take({ ...line, state: "withdrawn" });
  assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, fresh.title);
  assert.deepEqual(states.at(-1), [true, 0]);
  for (const state of ["left", "settled", "expired"]) {
    layer.take(fresh);
    layer.take({ ...fresh, state });
    assert.equal(dialog.open, false, state);
  }
  layer.take(line);
  layer.clear();
  assert.deepEqual([dialog.open, states.at(-1)], [false, [false, 0]]);
});

test("what is no card is not shown", () => {
  const { layer, dialog } = layered();
  for (const item of [
    null,
    "card",
    { ...line, verdicts: ["approve"] },
    { ...line, facts: [{ label: "To", value: 7, untrusted: false }] },
    { ...line, title: { html: "<b>" } },
    { ...line, kind: "ask" },
    { ...fresh, signing: undefined },
    { ...fresh, signing: "" },
    { ...line, signing: "x" },
  ]) {
    layer.take(item);
    assert.equal(readCard(item), undefined);
  }
  assert.equal(dialog.open, false);
});

test("a change is signed on the account's pages, settled, and made again to the letter", async () => {
  const { layer, button, home, store, left, confirmations, wait } = layered();
  const [, first, repeated] = vectors.calls as [Json, Json, Json];
  const asked = JSON.parse(first.frame);

  // The call is answered with a card, and kept by it.
  const answer = confirmations.call(asked.op, asked.args, asked.idem);
  const call = home.sent.at(-1) as Json;
  assert.deepEqual({ ...call, id: asked.id }, asked);
  home.say({ t: "ret", id: call.id, refusal: vectors.confirm.rejection });
  assert.deepEqual(await answer, { refusal: vectors.confirm.rejection });

  // Its card comes by the stream. Signing leaves for the account's pages with what they sign.
  layer.take(fresh);
  button("Sign").click();
  assert.deepEqual(left, []);
  wait(GUARD_MS);
  button("Sign").click();
  assert.deepEqual(left, ["https://accounts.example/account/sign#eyJwdXJwb3NlIjoiY29uZmlybSJ9"]);
  assert.equal(home.sent.filter(({ op }) => op === "system.settle").length, 0);

  // Back from them, in a page that remembers only what the tab kept.
  const { sync, home: later } = wired();
  sync.start();
  later.greet();
  const back = new Confirmations(sync, store, "https://accounts.example", () => {});
  assert.deepEqual(back.returned(), { kind: "confirm", card: CARD, revision: 3 });
  assert.equal(back.returned(), undefined);
  const done = back.signed(CARD, 3, "c2lnbmVk");
  const settled = later.sent.at(-1) as Json;
  assert.deepEqual([settled.op, settled.args], ["system.settle", { card: CARD, revision: 3, verdict: "sign", signed: "c2lnbmVk" }]);
  later.say({ t: "ret", id: settled.id, ok: { settled: { card: CARD, revision: 3, verdict: "sign" } } });
  await settle();

  // The call made again is the vector's, byte for byte but for its number.
  const again = later.sent.at(-1) as Json;
  assert.equal(JSON.stringify({ ...again, id: repeated.id }), repeated.frame);
  later.say({ t: "ret", id: again.id, ok: { stored: { entry: "e", revision: 1 } } });
  assert.deepEqual(await done, { asked: { op: asked.op, args: asked.args, idem: asked.idem }, outcome: { ok: { stored: { entry: "e", revision: 1 } } } });

  // It is made once: signed again, nothing waits for the card.
  const twice = back.signed(CARD, 3, "c2lnbmVk");
  const resettle = later.sent.at(-1) as Json;
  later.say({ t: "ret", id: resettle.id, ok: {} });
  assert.deepEqual(await twice, { outcome: { ok: {} } });
  assert.equal(later.sent.filter(({ t }) => t === "call").length, 3);
});

test("a card that did not settle, or was cancelled, makes no call", async () => {
  const { layer, button, home, store, confirmations } = layered();
  const [, first] = vectors.calls as [Json, Json];
  const asked = JSON.parse(first.frame);
  const answer = confirmations.call(asked.op, asked.args, asked.idem);
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: vectors.confirm.rejection });
  await answer;

  const refused = confirmations.signed(CARD, 3, "forged");
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: vectors.rejections[1].rejection });
  assert.deepEqual(await refused, { outcome: { refusal: vectors.rejections[1].rejection } });
  assert.equal(home.sent.filter(({ op }) => op === asked.op).length, 1);
  assert.notEqual(store.getItem("cyfr.waiting"), "{}");

  layer.take(fresh);
  button("Cancel").click();
  assert.equal(home.sent.at(-1)?.args.verdict, "cancel");
  assert.equal(store.getItem("cyfr.waiting"), "{}");
});
