// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import { elsewhere } from "../src/confirm.ts";
import { boot } from "../src/shell.ts";
import { FakeClock, type FakeElement, FakeHome, FakeStore, type Json, fakeDocument, settle } from "./fakes.ts";

const FRAME = "frm_01a09fee-045b-770b-b745-a62792bb8798";
const CARD = "card_01a09fee-045b-770b-b745-a62792bb8798";
const line = { card: CARD, revision: 1, kind: "line", state: "open", title: "Send your key?", facts: [], verdicts: ["deny", "allow_once"] };

/** The kernel document over a fake home: its body, and what it left for. */
async function document_(with_: { store?: FakeStore; fragment?: string } = {}) {
  const document = fakeDocument();
  const home = new FakeHome();
  const clock = new FakeClock();
  const store = with_.store ?? new FakeStore();
  const left: string[] = [];
  const doors: object[] = [];
  let fragment = with_.fragment ?? "";
  await boot({
    dial: home.dial,
    clock,
    store,
    pages: "https://accounts.example",
    leave: (url) => void left.push(url),
    fragment: () => {
      const read = fragment;
      fragment = "";
      return read;
    },
    door: async (body) => (doors.push(body), { request: "cmVxdWVzdA" }),
    now: () => clock.now,
  });
  const [header, stage, form, system] = document.body.elements as [FakeElement, FakeElement, FakeElement, FakeElement];
  const [, status, signIn] = header.elements as [FakeElement, FakeElement, FakeElement];
  const frames = () => stage.elements.map((frame) => [frame.getAttribute("class"), frame.getAttribute("src")]);
  /** The socket's number for the stream `stream` on the newest socket. */
  const reading = (stream: string) => home.sent.find((frame) => frame.t === "sub" && frame.stream === stream)?.id as number;
  /** Ends the session, and with it every port the kernel holds. */
  const end = () => home.say({ t: "revoke", reason: "done" });
  /** The page of every frame the kernel ever made, mounted or not: what it would have fetched. */
  const fetched = () => document.made.filter(({ tagName }) => tagName === "iframe").map((frame) => frame.getAttribute("src"));
  return { home, clock, store, left, doors, stage, form, system, status, signIn, frames, fetched, reading, end };
}

/** Opens Weather Lookup as the application would, and loads its page. */
async function openFrame(kernel: Awaited<ReturnType<typeof document_>>): Promise<MessagePort> {
  const app = kernel.stage.elements[0] as FakeElement;
  app.dispatch("load");
  const port = app.posted[0]?.ports[0] as MessagePort;
  port.postMessage({ t: "open_frame", id: 1, entry: "t:local.weather-lookup", binding: "tincture" });
  await settle();
  const asked = kernel.home.sent.at(-1) as Json;
  kernel.home.say({ t: "ret", id: asked.id, ok: { opened: { frame: FRAME, entry: "t:local.weather-lookup:0.5.0", path: `/_t/${FRAME}/index.html`, title: "Weather Lookup" } } });
  await settle();
  return port;
}

test("a session's kernel reads its cards and mounts the application the home names", async () => {
  const kernel = await document_();
  assert.deepEqual(kernel.frames(), []);
  kernel.home.greet("app1");
  assert.deepEqual(kernel.home.sent.slice(1), [{ t: "sub", id: 1, stream: "system.cards", args: {} }]);
  assert.deepEqual(kernel.frames(), [["app", "/_app/app1/index.html"]]);
  assert.equal(kernel.signIn.hidden, true);
  // A bundle named as no bundle is not loaded.
  kernel.home.say({ t: "ready", activation: "act_1", session_expires: 1, app: "../../login" });
  assert.deepEqual(kernel.frames(), [["app", "/_app/app1/index.html"]]);
  kernel.end();
});

test("a revoke leaves no frame mounted: sign-in stands alone", async () => {
  const kernel = await document_();
  kernel.home.greet("app1");
  await openFrame(kernel);
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  assert.equal(kernel.system.open, true);
  assert.equal(kernel.frames().length, 2);

  kernel.home.say({ t: "revoke", reason: "signed_out" });
  // The card closing tells the layer nothing is open, and that loads no application again.
  assert.deepEqual(kernel.frames(), []);
  assert.deepEqual([kernel.system.open, kernel.form.open, kernel.signIn.hidden], [false, false, false]);
  assert.equal(kernel.status.textContent, "Sign in to open your CYFR.");
  kernel.clock.advance(60_000);
  await settle();
  assert.deepEqual(kernel.frames(), []);
  assert.equal(kernel.home.sockets.length, 1);

  // With no session at all, the same.
  const fresh = await document_();
  fresh.home.last.heard.open();
  fresh.home.say({ t: "revoke", reason: "no_session" });
  assert.deepEqual([fresh.frames(), fresh.signIn.hidden], [[], false]);
  fresh.signIn.click();
  await settle();
  assert.deepEqual([fresh.doors, fresh.left], [[{}], ["https://accounts.example/account/sign#cmVxdWVzdA"]]);
});

test("an open frame outlasts a reconnect of the same activation, and ends with another", async () => {
  const kernel = await document_();
  kernel.home.greet("app1");
  const app = await openFrame(kernel);
  const told: Json[] = [];
  app.onmessage = (event) => void told.push(event.data);
  const frame = kernel.stage.elements[1] as FakeElement;
  frame.dispatch("load");
  const port = frame.posted[0]?.ports[0] as MessagePort;
  const heard: Json[] = [];
  port.onmessage = (event) => void heard.push(event.data);
  port.postMessage({ t: "invoke", id: 1, ref: "r:local.http:2.0.4", fn: "api#fetch", args: {} });
  await settle();

  // The socket drops: the call's answer is lost and said so, and the frame stays.
  kernel.home.last.heard.close();
  await settle();
  assert.deepEqual(heard.map(({ id, refusal }) => [id, refusal.class]), [[1, "uncertain"]]);
  assert.equal(kernel.status.textContent, "Reconnecting…");
  kernel.clock.advance(250);
  kernel.home.greet("app1", "act_1");
  assert.equal(kernel.frames().length, 2);
  port.postMessage({ t: "invoke", id: 2, ref: "r:local.http:2.0.4", fn: "api#fetch", args: {} });
  await settle();
  assert.deepEqual(kernel.home.sent.at(-1), { t: "frame", frame_id: FRAME, msg: { t: "invoke", id: 2, ref: "r:local.http:2.0.4", fn: "api#fetch", args: {} } });
  kernel.home.say({ t: "frame", frame_id: FRAME, msg: { t: "result", id: 2, ok: 7 } });
  await settle();
  assert.deepEqual(heard.at(-1), { t: "result", id: 2, ok: 7 });

  // The home ran anew: its frames' rows are gone, so the frame is closed and the application told.
  kernel.home.last.heard.close();
  kernel.clock.advance(250);
  kernel.home.greet("app1", "act_2");
  await settle();
  assert.deepEqual(kernel.frames(), [["app", "/_app/app1/index.html"]]);
  assert.deepEqual(told.at(-1), { t: "frame_verb", frame_id: FRAME, verb: "close", args: {} });
  assert.equal(kernel.home.sent.some(({ t, frame_id }) => t === "frame" && frame_id === FRAME), false);
  kernel.end();
});

test("back from the account's pages, only the tab that asked settles the card and makes the call", async () => {
  // The originating tab: it holds the call, and left to sign its card.
  const store = new FakeStore();
  store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: { op: "vault.put", args: { entry: "e", name: "OpenAI", kind: "api_key" }, idem: "k1" } }));
  store.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 2 }));
  const origin = await document_({ store, fragment: "c2lnbmVk" });
  origin.home.greet();
  await settle();
  const settled = origin.home.sent.at(-1) as Json;
  assert.deepEqual([settled.op, settled.args], ["system.settle", { card: CARD, revision: 2, verdict: "sign", signed: "c2lnbmVk" }]);
  origin.home.say({ t: "ret", id: settled.id, ok: {} });
  await settle();
  const again = origin.home.sent.at(-1) as Json;
  assert.deepEqual([again.op, again.idem, again.confirmation], ["vault.put", "k1", CARD]);
  origin.home.say({ t: "ret", id: again.id, ok: { stored: { entry: "e", revision: 1 } } });
  await settle();
  assert.equal(origin.form.querySelectorAll("h2")[0]?.textContent, "Stored");

  // A tab handed the same return without the call: nothing is settled, and it says why.
  const other = new FakeStore();
  other.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 2 }));
  const stranger = await document_({ store: other, fragment: "c2lnbmVk" });
  stranger.home.greet();
  await settle();
  assert.equal(stranger.home.sent.some(({ t }) => t === "call"), false);
  assert.deepEqual(stranger.form.querySelectorAll("p").map((said) => said.textContent)[0], elsewhere().message);

  // A fragment that no hand-off of this tab waits for is not read as a signature.
  const plain = await document_({ fragment: "c2lnbmVk" });
  plain.home.greet();
  await settle();
  assert.deepEqual([plain.doors, plain.home.sent.some(({ t }) => t === "call")], [[], false]);
  for (const kernel of [origin, stranger, plain]) kernel.end();
});

test("a sign-in's return is exchanged at the door before the socket opens", async () => {
  const store = new FakeStore();
  store.setItem("cyfr.handoff", JSON.stringify({ kind: "sign_in" }));
  const kernel = await document_({ store, fragment: "c2lnbmVk" });
  assert.deepEqual(kernel.doors, [{ signed: "c2lnbmVk" }]);
  assert.equal(store.getItem("cyfr.handoff"), null);
  assert.equal(kernel.home.sockets.length, 1);
});

test("a revoke with a card open and a newer application waiting never makes a frame, at any point", async () => {
  const kernel = await document_();
  kernel.home.greet("app1");
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  // A newer bundle is named while the card is open: it waits for the card to close.
  kernel.home.last.heard.close();
  kernel.clock.advance(250);
  kernel.home.greet("app2");
  assert.deepEqual(kernel.fetched(), ["/_app/app1/index.html"]);
  assert.equal(kernel.system.open, true);

  // The revoke ends the card stream, which closes the card, which is when the waiting bundle would load.
  kernel.home.say({ t: "revoke", reason: "signed_out" });
  await settle();
  kernel.clock.advance(60_000);
  await settle();
  assert.deepEqual(kernel.fetched(), ["/_app/app1/index.html"]);
  assert.deepEqual([kernel.frames(), kernel.system.open, kernel.form.open, kernel.signIn.hidden], [[], false, false, false]);
});

test("a revoke while a signed card is being settled opens nothing over sign-in afterwards", async () => {
  const store = new FakeStore();
  store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: { op: "channel.pair", args: { platform: "telegram", bot: "e" }, idem: "k1" } }));
  store.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 2 }));
  const kernel = await document_({ store, fragment: "c2lnbmVk" });
  kernel.home.greet();
  kernel.home.say({ t: "ev", id: kernel.reading("system.cards"), seq: 1, data: line });
  await settle();
  assert.equal(kernel.home.sent.at(-1)?.op, "system.settle");
  const shows = [kernel.form.shows, kernel.system.shows];

  // The settlement is cut off by the revoke: its end is the last session's, and says nothing in this one.
  kernel.home.say({ t: "revoke", reason: "signed_out" });
  await settle();
  await settle();
  assert.deepEqual([kernel.form.shows, kernel.system.shows], shows);
  assert.deepEqual([kernel.form.open, kernel.system.open, kernel.frames(), kernel.signIn.hidden], [false, false, [], false]);
  assert.equal(kernel.status.textContent, "Sign in to open your CYFR.");
});
