// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import { readFileSync, readdirSync } from "node:fs";

import { mayRequest } from "../src/allow.ts";
import { Frames } from "../src/frames.ts";
import { type FakeElement, type Json, fakeDocument, settle } from "./fakes.ts";

const FRAME = "frm_01a09fee-045b-770b-b745-a62792bb8798";
const PAGE = `/_t/${FRAME}/index.html`;

/** Every operation and stream the catalog names, read from the catalog itself. */
function operations(): string[] {
  const catalog = new URL("../../../../contracts/catalog/", import.meta.url);
  return readdirSync(catalog).flatMap((file) => [...readFileSync(new URL(file, catalog), "utf8").matchAll(/^ {2}([a-z_]+\.[a-z_]+):$/gm)].map(([, name]) => name as string));
}

function managed(carried = true) {
  const stage = fakeDocument().createElement("main");
  stage.clientWidth = 800;
  stage.clientHeight = 600;
  const sent: [string, Json][] = [];
  const told: Json[] = [];
  const frames = new Frames(stage as unknown as HTMLElement, {
    send: (frameId, msg) => (sent.push([frameId, msg as Json]), carried),
    tell: (message) => void told.push(message),
  });
  /** Opens the frame, loads its page, and resolves to the page's end of the port. */
  const load = () => {
    assert.equal(frames.open(FRAME, PAGE), true);
    const frame = stage.elements[0] as FakeElement;
    frame.dispatch("load");
    const port = frame.posted[0]?.ports[0] as MessagePort;
    const heard: Json[] = [];
    port.onmessage = (event) => void heard.push(event.data);
    return { frame, port, heard };
  };
  return { frames, stage, sent, told, load };
}

test("a frame is sandboxed, opens only its own page, and gets one port once", () => {
  const { frames, stage, load } = managed();
  for (const [frame, path] of [
    [FRAME, "/"],
    [FRAME, `/_t/${FRAME.replace("8798", "0000")}/index.html`],
    [FRAME, `https://evil.example/_t/${FRAME}/index.html`],
    [FRAME, `/_t/${FRAME}/../../login`],
    [FRAME, `/_t/${FRAME}/index.html?next=//evil.example`],
    ["frm_1", "/_t/frm_1/index.html"],
    ["../..", "/_t/../../index.html"],
  ]) {
    assert.equal(frames.open(frame as string, path as string), false, path);
  }
  assert.equal(stage.elements.length, 0);

  const { frame, port } = load();
  assert.deepEqual(
    ["sandbox", "allow", "src", "referrerpolicy"].map((name) => frame.getAttribute(name)),
    ["allow-scripts", "", PAGE, "no-referrer"],
  );
  assert.deepEqual(frame.posted.map(({ data, origin, ports }) => [data, origin, ports.length]), [[{ cyfr: "port", frame: FRAME }, "*", 1]]);
  // A page it navigates to later gets none, and it does not open twice.
  frame.dispatch("load");
  assert.equal(frame.posted.length, 1);
  assert.equal(frames.open(FRAME, PAGE), false);
  port.close();
});

test("a frame's call is carried to the home as that frame's, and its answer comes back", async () => {
  const { frames, sent, load } = managed();
  const { port, heard } = load();
  const invoke = { t: "invoke", id: 1, ref: "r:local.http:2.0.4", fn: "api#fetch", args: { url: "https://wttr.in/Paris?format=j1" } };
  port.postMessage(invoke);
  await settle();
  assert.deepEqual(sent, [[FRAME, invoke]]);

  frames.deliver(FRAME, { t: "event", id: 1, event: { type: "execution.started" } });
  frames.deliver(FRAME, { t: "result", id: 1, ok: { ok: { status: 200 } } });
  // What is no answer to a frame, or for no open frame, goes nowhere.
  frames.deliver(FRAME, { t: "result", id: 1, ok: 1, refusal: {} });
  frames.deliver(FRAME, { t: "sys_state", open: true });
  frames.deliver(FRAME, "<script>");
  frames.deliver(FRAME.replace("8798", "0000"), { t: "result", id: 1, ok: 1 });
  await settle();
  assert.deepEqual(heard, [
    { t: "event", id: 1, event: { type: "execution.started" } },
    { t: "result", id: 1, ok: { ok: { status: 200 } } },
  ]);
  port.close();
});

test("what is not a frame's to say is never carried, and a call among it is refused by its number", async () => {
  const { sent, told, load } = managed();
  const { port, heard } = load();
  for (const message of [
    { t: "op", id: 1, op: "vault.put", args: {}, idem: "k" },
    { t: "call", id: 2, op: "system.settle", args: { card: "c", revision: 1, verdict: "allow_always" } },
    { t: "sub", id: 3, stream: "system.cards", args: {}, credit: 9 },
    { t: "invoke", id: 4, ref: "vault.put", fn: "api#fetch", args: {} },
    { t: "invoke", id: 5, ref: "r:local.http:2.0.4", fn: "api#fetch", args: {}, op: "vault.put" },
    { t: "invoke", id: 6, ref: "r:local.http:2.0.4", fn: "", args: {} },
    { t: "request", id: 7, operation: "message.send", args: "<b>" },
    { t: "request", id: 8, operation: "message.send", args: {}, confirmation: "card_1" },
    // With no number there is no call to answer: these are dropped.
    { t: "verb", verb: "settings", args: {} },
    { t: "verb", verb: "title", args: { title: "x", html: "<b>" } },
    { t: "frame", frame_id: FRAME, msg: {} },
    { t: "invoke", id: -1, ref: "r:local.http:2.0.4", fn: "api#fetch", args: {} },
    { t: "invoke", id: "9", ref: "r:local.http:2.0.4", fn: "api#fetch", args: {} },
    "invoke",
    null,
  ]) {
    port.postMessage(message);
  }
  await settle();
  assert.deepEqual([sent, told], [[], []]);
  assert.deepEqual(heard.map(({ t, id, refusal }) => [t, id, refusal.class, refusal.reason, refusal.stage]), [1, 2, 3, 4, 5, 6, 7, 8].map((id) => ["result", id, "invalid_argument", "malformed", "surface"]));
  port.close();
});

test("an app's request is held to the list of what an app may ask, which is not the application's, and to a frame in sight", async () => {
  const { frames, sent, load } = managed();
  const { port, heard } = load();
  // Everything the catalog names, and what it does not: none is marked for an app to ask, whoever else may call it.
  const named = [...operations(), "share.forget", "vault.read", "__proto__", "constructor"];
  assert.ok(["message.send", "thread.stop", "frame.open", "run.start", "system.settle", "vault.put"].every((name) => named.includes(name)));
  const ask = () => {
    for (const [id, operation] of named.entries()) port.postMessage({ t: "request", id, operation, args: {} });
    return settle();
  };

  // A frame its person cannot see asks for nothing.
  await ask();
  assert.deepEqual(heard.splice(0).map(({ t, id, refusal }) => [t, id, refusal.class, refusal.reason]), named.map((_, id) => ["result", id, "forbidden", "hidden"]));
  frames.place(FRAME, { x: 0, y: 0, width: 100, height: 100 }, true);
  await ask();
  assert.deepEqual(heard.map(({ t, id, refusal }) => [t, id, refusal.class, refusal.reason]), named.map((_, id) => ["result", id, "forbidden", "not_requestable"]));
  assert.deepEqual(sent, []);
  for (const name of named) assert.equal(mayRequest(name), false, name);
  port.close();
});

test("a frame's verbs are the kernel's to answer, and its close ends it", async () => {
  const { stage, sent, told, load } = managed();
  const { port } = load();
  port.postMessage({ t: "verb", verb: "ready", args: {} });
  port.postMessage({ t: "verb", verb: "title", args: { title: "<b>Weather</b>" } });
  await settle();
  assert.deepEqual(told, [
    { t: "frame_verb", frame_id: FRAME, verb: "ready", args: {} },
    { t: "frame_verb", frame_id: FRAME, verb: "title", args: { title: "<b>Weather</b>" } },
  ]);
  assert.deepEqual(sent, []);

  port.postMessage({ t: "verb", verb: "close", args: {} });
  await settle();
  assert.equal(stage.elements.length, 0);
  assert.deepEqual(sent, [[FRAME, { t: "close" }]]);
  assert.deepEqual(told.at(-1), { t: "frame_verb", frame_id: FRAME, verb: "close", args: {} });
});

test("a frame and the home tell each other values, which nothing answers", async () => {
  const { frames, sent, load } = managed();
  const { port, heard } = load();
  const values = [null, 0, "said", [1, { a: [] }], { t: "close" }];
  for (const value of values) port.postMessage({ t: "tell", value });
  // One that says no value, or more than one, is none.
  for (const none of [{ t: "tell" }, { t: "tell", value: undefined }, { t: "tell", id: 1, value: 1 }, { t: "told", value: 1 }]) port.postMessage(none);
  await settle();
  assert.deepEqual(sent, values.map((value) => [FRAME, { t: "tell", value }]));
  // The one with a number is refused by it, as any message with one that is no frame's to say.
  assert.deepEqual(heard.splice(0).map(({ id, refusal }) => [id, refusal.reason]), [[1, "malformed"]]);

  for (const value of values) frames.deliver(FRAME, { t: "told", value });
  for (const none of [{ t: "told" }, { t: "told", id: 1, value: 1 }, { t: "tell", value: 1 }]) frames.deliver(FRAME, none);
  await settle();
  assert.deepEqual(heard.splice(0), values.map((value) => ({ t: "told", value })));

  // It waits for nothing: when the socket is lost there is nothing of it to answer.
  frames.lost();
  await settle();
  assert.deepEqual(heard, []);
  port.close();
});

test("the home ends a frame, and is not told what it said itself", () => {
  const { frames, stage, sent, load } = managed();
  load();
  frames.deliver(FRAME, { t: "closed" });
  assert.equal(stage.elements.length, 0);
  assert.deepEqual(sent, []);
});

test("a call that could not be sent is answered so", async () => {
  const { load } = managed(false);
  const { port, heard } = load();
  port.postMessage({ t: "tell", value: 1 });
  port.postMessage({ t: "invoke", id: 4, ref: "r:local.http:2.0.4", fn: "api#fetch", args: {} });
  await settle();
  assert.deepEqual([heard.length, heard[0]?.t, heard[0]?.id, heard[0]?.refusal.class], [1, "result", 4, "unavailable"]);
  port.close();
});

test("a frame is placed where the application says, and never past the stage", () => {
  const { frames, load } = managed();
  const { frame, port } = load();
  assert.equal(frame.hidden, true);
  frames.place(FRAME, { x: 500, y: -40, width: 600, height: 300 }, true);
  assert.deepEqual([frame.hidden, frame.style], [false, { left: "500px", top: "0px", width: "300px", height: "260px" }]);
  frames.place(FRAME, { x: 900, y: 0, width: 100, height: 100 }, true);
  assert.equal(frame.hidden, true);
  frames.place(FRAME, { x: 0, y: 0, width: 100, height: 100 }, false);
  assert.equal(frame.hidden, true);
  port.close();
});

test("a frame outlasts the socket, and what it asked that was not answered is answered uncertain", async () => {
  const { frames, stage, sent, load } = managed();
  const { port, heard } = load();
  const invoke = (id: number) => ({ t: "invoke", id, ref: "r:local.http:2.0.4", fn: "api#fetch", args: {} });
  port.postMessage(invoke(1));
  port.postMessage(invoke(2));
  await settle();
  frames.deliver(FRAME, { t: "event", id: 2, event: {} });
  frames.deliver(FRAME, { t: "result", id: 1, ok: 1 });

  frames.lost();
  frames.lost();
  await settle();
  assert.deepEqual(heard.map(({ t, id, refusal }) => [t, id, refusal?.class]), [
    ["event", 2, undefined],
    ["result", 1, undefined],
    ["result", 2, "uncertain"],
  ]);
  // The frame is still open, and asks again over the socket that came back.
  assert.equal(stage.elements.length, 1);
  port.postMessage(invoke(3));
  await settle();
  assert.deepEqual(sent.at(-1), [FRAME, invoke(3)]);
  port.close();
});
