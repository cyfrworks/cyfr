// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { after, test } from "node:test";

import { readFileSync, readdirSync } from "node:fs";

import { mayRequest } from "../src/allow.ts";
import { Bar } from "../src/bar.ts";
import { Guard } from "../src/cards.ts";
import { CREDENTIAL_ASKS, Frames, LINK_MS } from "../src/frames.ts";
import { readFromFrame } from "../src/wire/port.ts";
import { type FakeElement, type Json, fakeDocument, settle } from "./fakes.ts";

const FRAME = "frm_01a09fee-045b-770b-b745-a62792bb8798";
const PAGE = `/_t/${FRAME}/index.html`;

/** Every operation and stream the catalog names, read from the catalog itself. */
function operations(): string[] {
  const catalog = new URL("../../../../contracts/catalog/", import.meta.url);
  return readdirSync(catalog).flatMap((file) => [...readFileSync(new URL(file, catalog), "utf8").matchAll(/^ {2}([a-z_]+\.[a-z_]+):$/gm)].map(([, name]) => name as string));
}

/** What ends each test's frames. A port one left open would keep its process waiting. */
const ends: (() => void)[] = [];
after(() => {
  for (const end of ends) end();
});

function managed(carried = true) {
  const stage = fakeDocument().createElement("main");
  stage.clientWidth = 800;
  stage.clientHeight = 600;
  const sent: [string, Json][] = [];
  const told: Json[] = [];
  /** Whether a card or a form is open. */
  const over = { waits: false };
  const secrets: { name: string; entry: string; end(saved: boolean | undefined): void }[] = [];
  const frames = new Frames(stage as unknown as HTMLElement, {
    send: (frameId, msg) => (sent.push([frameId, msg as Json]), carried),
    tell: (message) => void told.push(message),
    credential: (name, entry) => new Promise((end) => void secrets.push({ name, entry, end })),
  }, new Bar(new Guard(() => performance.now()), () => over.waits));
  ends.push(() => frames.closeAll());
  /** Puts the frame in its person's sight, or out of it. */
  const show = (visible = true) => frames.place(FRAME, { x: 0, y: 0, width: 100, height: 100 }, visible);
  /** Opens the frame, loads its page, and gives the page's end of the port. */
  const load = () => {
    assert.equal(frames.open(FRAME, PAGE, { entry: "t:local.a:1.0.0" }), true);
    const frame = stage.elements[0] as FakeElement;
    frame.dispatch("load");
    const port = frame.posted[0]?.ports[0] as MessagePort;
    const heard: Json[] = [];
    port.onmessage = (event) => void heard.push(event.data);
    return { frame, port, heard };
  };
  return { frames, stage, sent, told, secrets, over, bar: frames.bar.element as unknown as FakeElement, show, load };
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
  assert.deepEqual(frame.posted.map(({ data, origin, ports }) => [data, origin, ports.length]), [[{ cyfr: "port", frame: FRAME, canvas: null, thread: null, subject: null }, "*", 1]]);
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
    { t: "verb", verb: "navigate", args: { url: "/" } },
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
  const { sent, show, load } = managed();
  const { port, heard } = load();
  // Everything the catalog names, and what it does not: none is marked for an app to ask, whoever else may call it.
  const named = [...operations(), "share.forget", "vault.read", "no_such.operation"];
  assert.ok(["message.send", "thread.stop", "frame.open", "run.start", "system.settle", "vault.put"].every((name) => named.includes(name)));
  const ask = (from = 0) => {
    for (const [nth, operation] of named.entries()) port.postMessage({ t: "request", id: from + nth, operation, args: {} });
    return settle();
  };

  // A frame its person cannot see asks for nothing.
  await ask();
  assert.deepEqual(heard.splice(0), named.map((_, id) => ({ t: "result", id, ok: { cancelled: {} } })));
  show();
  await settle();
  heard.length = 0;
  await ask(named.length);
  assert.deepEqual(heard.map(({ t, id, refusal }) => [t, id, refusal.class, refusal.reason]), named.map((_, nth) => ["result", named.length + nth, "forbidden", "not_requestable"]));
  assert.deepEqual(sent, []);
  for (const name of [...named, "__proto__", "constructor"]) assert.equal(mayRequest(name), false, name);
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

const wire: Json = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/tincture_wire.json", import.meta.url), "utf8"));

/** A message of the shipped wire's shell, as a frame's port carries it, or nothing where the port has none like it. */
function carriedAs({ verb, args = {} }: Json): Json | undefined {
  const { call: id, ...rest } = args;
  const named = "call" in args ? { id } : {};
  switch (verb) {
    case "ready":
    case "close":
    case "title":
    case "settings":
    case "show":
      return { t: "verb", verb, args };
    case "open":
      return "card" in args ? { t: "open_link", ...named, ...rest } : { t: "verb", verb, ...named, args: rest };
    case "credential":
      return { t: "credential", id: 1, ...args };
    case "prefs":
      return { t: "prefs", ...named, base: 1, ...rest };
    case "card":
    case "request":
      return { t: verb, ...named, ...rest };
  }
  return undefined;
}

test("what the shipped wire takes of a page is taken, and what it refuses is refused", () => {
  const taken = (wire.shell as Json[]).map(({ message }) => [message, carriedAs(message)] as const).filter(([, as]) => as);
  assert.ok(taken.length >= 20);
  for (const [message, as] of taken) assert.deepEqual(readFromFrame(as), as, JSON.stringify(message));
  let refused = 0;
  for (const { why, message } of wire.shell_invalid as Json[]) {
    const as = typeof message === "object" && message !== null && !Array.isArray(message) ? carriedAs(message) : undefined;
    // The envelope is the port's own, and so is how far a call is counted.
    if (!as || message.v !== 1 || "id" in message || typeof message.args !== "object" || /^frm_/.test(message.frame ?? "") === false || /call (past|is 0|that is not a whole number from 1)|call is not a whole number from 1/.test(why)) continue;
    assert.equal(readFromFrame(as), undefined, why);
    refused++;
  }
  assert.ok(refused >= 50, `${refused} refused`);
  for (const { why, message } of wire.state.refused as Json[]) {
    const { v: _v, type: t, call: id, ...rest } = message;
    if (id !== 0) assert.equal(readFromFrame({ t, ...("call" in message ? { id } : {}), ...rest }), undefined, why);
  }
  for (const { v: _v, type: t, call: id, ...rest } of wire.state.from_frame as Json[]) {
    const as = { t, ...(t === "put" ? { id } : {}), ...rest };
    assert.deepEqual(readFromFrame(as), as);
  }
});

test("a put, a tell and a link outside their bounds are no messages", () => {
  const put = { t: "put", id: 1, key: "k", value: 1, base: 0, send: false };
  const loop: Json = {};
  loop.self = loop;
  for (const good of [put, { ...put, key: "k".repeat(128) }, { ...put, value: null }, { ...put, value: "x".repeat(3070) }]) assert.ok(readFromFrame(good));
  for (const bad of [{ key: "" }, { key: "k".repeat(129) }, { key: "a b" }, { key: "a\n" }, { value: undefined }, { value: "x".repeat(3071) }, { value: "é".repeat(1536) }, { value: loop }, { value: 1n }, { base: -1 }]) {
    assert.equal(readFromFrame({ ...put, ...bad }), undefined);
  }
  assert.equal(readFromFrame({ t: "tell", value: "x".repeat(3071) }), undefined);
  const link = { t: "open_link", id: 1, card: "msg_1", revision: 1 };
  for (const url of ["https://example.com/plan?week=12", "HTTP://example.com", "https://[::1]:8443/"]) assert.ok(readFromFrame({ ...link, url }), url);
  for (const url of ["javascript:alert(1)", "data:text/html,x", " https://a.example", "//a.example", "https://", "https://a@b.example", "https://a:b@c.example", `https://a.example/${"x".repeat(4096)}`]) {
    assert.equal(readFromFrame({ ...link, url }), undefined, url);
  }
});

test("what a frame reads, keeps and does goes to the home as that frame's, and nothing of it is the kernel's to answer", async () => {
  const { frames, sent, told, show, load } = managed();
  const { port, heard } = load();
  show();
  const messages = [
    { t: "sub", id: 1, stream: "cards.changes", subject: null },
    { t: "put", id: 2, key: "draft", value: { days: 4 }, base: 0, send: true },
    { t: "card", id: 3, acts: [{ card: "msg_1", act: "dismiss" }] },
    { t: "prefs", id: 4, document: { widgets: {} }, base: 3 },
    { t: "unsub", id: 1 },
  ];
  for (const message of messages) port.postMessage(message);
  await settle();
  assert.deepEqual([sent, told], [messages.map((message) => [FRAME, message]), []]);
  heard.length = 0;
  frames.deliver(FRAME, { t: "result", id: 2, ok: { saved: { revision: 1 } } });
  await settle();
  assert.deepEqual(heard.splice(0), [{ t: "result", id: 2, ok: { saved: { revision: 1 } } }]);
  // The stream it let go and the put that was answered are not waited for.
  frames.lost();
  await settle();
  assert.deepEqual(heard.map(({ id, refusal }) => [id, refusal.class]), [[3, "uncertain"], [4, "uncertain"]]);
  port.close();
});

test("a stream is the home's to say of until its socket is lost, and then its page is told", async () => {
  const { frames, load } = managed();
  const { port, heard } = load();
  port.postMessage({ t: "sub", id: 1, stream: "frame.state", subject: null });
  await settle();
  const said = [{ type: "subscribed" }, { type: "event", stream: "frame.state", subject: null, id: null, data: { key: "draft", revision: 1 } }, { type: "snapshot", at: "2026-12-10T09:31:00Z", revision: 1 }];
  for (const event of said) frames.deliver(FRAME, { t: "event", id: 1, event });
  frames.lost();
  frames.lost();
  await settle();
  assert.deepEqual(heard.slice(0, -1).map(({ event }) => event), said);
  assert.deepEqual([heard.length, heard.at(-1)?.id, heard.at(-1)?.refusal.class], [4, 1, "uncertain"]);
  port.close();
});

test("a frame is told of its place as it changes, once each, and of its thread by the home alone", async () => {
  const { frames, load } = managed();
  const { port, heard } = load();
  const rect = { x: 0, y: 0, width: 100, height: 100 };
  const covered = [{ x: 0, y: 0, width: 10, height: 10 }];
  frames.place(FRAME, rect, true, "desk", []);
  frames.place(FRAME, { ...rect, x: 5 }, true, "desk", []);
  frames.place(FRAME, rect, true, "hand", covered);
  frames.place(FRAME, rect, false);
  // Wholly outside the stage it is out of sight, whatever the application says.
  frames.place(FRAME, { ...rect, x: 900 }, true);
  frames.place(FRAME, rect, true);
  await settle();
  assert.deepEqual(heard.splice(0).map(({ on, value }) => [on, value]), [["posture", "desk"], ["covered", []], ["state", "live"], ["posture", "hand"], ["covered", covered], ["state", "frozen"], ["state", "live"]]);
  for (const on of ["canvas", "subject", "installed"]) frames.deliver(FRAME, { t: "told", on, value: 1 });
  for (const on of ["state", "posture", "covered", "other"]) frames.deliver(FRAME, { t: "told", on, value: 1 });
  await settle();
  assert.deepEqual(heard.map(({ on }) => on), ["canvas", "subject", "installed"]);
  port.close();
});

test("a frame's page is told with its port what the home opened it on", () => {
  const { frames, stage } = managed();
  const thread = { kind: "daily", id: "daily", title: "Today" };
  const appearance = { mode: "dark", accent: "rgb(141, 179, 255)", locale: "pt-PT", time_zone: "Europe/Lisbon", safe_areas: { top: 0, right: 0, bottom: 0, left: 0 } } as const;
  frames.look(appearance);
  assert.equal(frames.open(FRAME, PAGE, { frame: "frm_other", path: PAGE, canvas: { person: { name: null } }, thread }), true);
  const frame = stage.elements[0] as FakeElement;
  frame.dispatch("load");
  assert.deepEqual(frame.posted[0]?.data, { cyfr: "port", frame: FRAME, canvas: { person: { name: null }, appearance }, thread, subject: null });
  frames.closeAll();
});

test("what a frame shows its person is the application's to do, and only while they see it", async () => {
  const { sent, told, show, load } = managed();
  const { port, heard } = load();
  const asks = [
    { t: "verb", verb: "settings", args: { page: "aqua", ref: "thr_1" } },
    { t: "verb", verb: "show", args: { file: "msg_1/0-Trip.pdf" } },
    { t: "verb", verb: "open", id: 1, args: { ref: "t:local.pictures", subject: { kind: "file", id: "trips/lisbon.png" } } },
  ];
  const others = [
    { t: "card", id: 2, acts: [{ card: "msg_1", act: "dismiss" }] },
    { t: "prefs", id: 3, document: {}, base: 0 },
    { t: "open_link", id: 4, card: "msg_1", revision: 1, url: "https://a.example" },
  ];
  for (const message of [...asks, ...others]) port.postMessage(message);
  await settle();
  assert.deepEqual([sent, told], [[], []]);
  assert.deepEqual(heard.splice(0), [1, 2, 3, 4].map((id) => ({ t: "result", id, ok: { cancelled: {} } })));
  show();
  asks[2] = { ...asks[2], id: 5 } as (typeof asks)[number];
  for (const message of asks) port.postMessage(message);
  await settle();
  assert.deepEqual(told, asks.map(({ verb, args }) => ({ t: "frame_verb", frame_id: FRAME, verb, args })));
  assert.deepEqual([heard.at(-1), sent], [{ t: "result", id: 5, ok: { opened: {} } }, []]);
  port.close();
});

test("a link is opened by its person's press, once the home found it in its card", async () => {
  const { frames, sent, bar, show, load } = managed();
  const { port, heard } = load();
  show();
  await settle();
  heard.length = 0;
  const ask = async (id: number, url: string) => {
    port.postMessage({ t: "open_link", id, card: "msg_1", revision: 7, url });
    await settle();
  };
  const answers = () => heard.splice(0).map(({ id, ok, refusal }) => [id, ok ? Object.keys(ok)[0] : refusal.class]);
  await ask(1, "https://Example.com/plan?week=12");
  assert.deepEqual(sent.at(-1)?.[1], { t: "open_link", id: 1, card: "msg_1", revision: 7, url: "https://Example.com/plan?week=12" });
  assert.equal(bar.hidden, true);
  // A card that does not hold it opens nothing.
  frames.deliver(FRAME, { t: "result", id: 1, refusal: { class: "not_found", reason: "no_such_link", message: "No.", stage: "handler" } });
  await settle();
  assert.deepEqual([bar.hidden, answers()], [true, [[1, "not_found"]]]);

  await ask(2, "https://Example.com/plan?week=12");
  frames.deliver(FRAME, { t: "result", id: 2, ok: { found: {} } });
  await settle();
  // The host it goes to is the kernel's to say, and nothing of the page's is.
  const link = bar.querySelectorAll("a")[0] as FakeElement;
  assert.deepEqual([bar.hidden, bar.querySelectorAll("p")[0]?.textContent, answers()], [false, "Open example.com in a new tab?", []]);
  assert.deepEqual(["href", "target", "rel"].map((name) => link.getAttribute(name)), ["https://Example.com/plan?week=12", "_blank", "noopener noreferrer"]);
  // A click that was on its way as the bar came is not this link's.
  assert.equal(link.dispatch("click").defaultPrevented, true);
  assert.equal(bar.hidden, false);
  await new Promise((resolve) => setTimeout(resolve, 410));
  assert.equal(link.dispatch("click").defaultPrevented, false);
  await settle();
  assert.deepEqual([bar.hidden, answers()], [true, [[2, "opened"]]]);

  // One that waits stands until it is answered: another is let go at once. Cancel and the frame's own end answer it.
  for (const id of [3, 4]) {
    await ask(id, `https://${id}.example`);
    frames.deliver(FRAME, { t: "result", id, ok: { found: {} } });
  }
  assert.equal(bar.querySelectorAll("strong")[0]?.textContent, "3.example");
  bar.querySelectorAll("button")[0]?.click();
  await settle();
  assert.deepEqual([bar.hidden, answers()], [true, [[4, "cancelled"], [3, "cancelled"]]]);
  await ask(5, "https://five.example");
  frames.deliver(FRAME, { t: "result", id: 5, ok: { found: {} } });
  assert.equal(bar.hidden, false);
  frames.close(FRAME);
  assert.equal(bar.hidden, true);
});

test("a link the home found while a card or a form is open is let go, and never asked about beneath it", async () => {
  const { frames, bar, show, load, over } = managed();
  const { port, heard } = load();
  show();
  port.postMessage({ t: "open_link", id: 1, card: "msg_1", revision: 7, url: "https://a.example" });
  await settle();
  over.waits = true;
  frames.deliver(FRAME, { t: "result", id: 1, ok: { found: {} } });
  await settle();
  assert.deepEqual([bar.hidden, heard.at(-1)], [true, { t: "result", id: 1, ok: { cancelled: {} } }]);
});

test("a link nobody found in a card is never asked about under another call's number", async () => {
  const { frames, sent, bar, show, load } = managed();
  const { port, heard } = load();
  show();
  await settle();
  heard.length = 0;
  const link = (id: number, url: string) => ({ t: "open_link", id, card: "msg_1", revision: 7, url });
  // The home's word on one is no word on what is asked since by the same number, whatever the first was.
  port.postMessage(link(1, "https://a.example"));
  port.postMessage(link(1, "https://evil.example"));
  port.postMessage({ t: "invoke", id: 2, ref: "r:local.http:2.0.4", fn: "api#fetch", args: {} });
  port.postMessage({ t: "unsub", id: 2 });
  port.postMessage(link(2, "https://evil.example"));
  await settle();
  assert.deepEqual(sent.map(([, { t, id, url }]) => [t, id, url]), [["open_link", 1, "https://a.example"], ["invoke", 2, undefined]]);
  assert.deepEqual(heard.splice(0).map(({ id, refusal }) => [id, refusal.reason]), [[1, "number_reused"], [2, "number_reused"]]);
  frames.deliver(FRAME, { t: "result", id: 2, ok: { found: {} } });
  assert.equal(bar.hidden, true);
  frames.deliver(FRAME, { t: "result", id: 1, ok: { found: {} } });
  assert.equal(bar.querySelectorAll("strong")[0]?.textContent, "a.example");
  port.close();
});

test("a frame in sight asks its person for a secret by name, and learns only whether one was stored", async () => {
  const { sent, told, secrets, show, load } = managed();
  const { port, heard } = load();
  port.postMessage({ t: "credential", id: 1, name: "weather-api" });
  await settle();
  assert.deepEqual([heard.splice(0), secrets.length], [[{ t: "result", id: 1, ok: { saved: false } }], 0]);
  show();
  await settle();
  heard.length = 0;
  port.postMessage({ t: "credential", id: 2, name: "weather-api" });
  await settle();
  assert.deepEqual([heard, secrets.map(({ name, entry }) => [name, entry])], [[], [["weather-api", "t:local.a:1.0.0"]]]);
  secrets[0]?.end(true);
  await settle();
  assert.deepEqual([heard, sent, told], [[{ t: "result", id: 2, ok: { saved: true } }], [], []]);
  port.close();
});

test("a frame the home revokes loses its port before its page, and says nothing more", async () => {
  const { frames, stage, sent, load } = managed();
  const { port } = load();
  const order: string[] = [];
  const close = MessagePort.prototype.close;
  const frame = stage.elements[0] as FakeElement;
  const remove = frame.remove.bind(frame);
  MessagePort.prototype.close = function () {
    order.push("port");
    close.call(this);
  };
  frame.remove = () => (order.push("page"), remove());
  const gone = new Promise((resolve) => port.addEventListener("close", resolve));
  try {
    frames.deliver(FRAME, { t: "closed" });
  } finally {
    MessagePort.prototype.close = close;
  }
  assert.deepEqual(order, ["port", "page"]);
  await gone;
  port.postMessage({ t: "tell", value: 1 });
  await settle();
  frames.place(FRAME, { x: 0, y: 0, width: 10, height: 10 }, true);
  frames.deliver(FRAME, { t: "told", value: 1 });
  assert.deepEqual([sent, stage.elements.length], [[], 0]);
});

test("a link is asked about by the home's one plain word, and by nothing else it could say", async () => {
  const { frames, bar, show, load } = managed();
  const { port, heard } = load();
  show();
  await settle();
  heard.length = 0;
  const none = [{}, null, true, "found", [], { refused: { reason: "not_found" } }, { found: {}, refused: {} }, { found: null }, { found: 1 }, { found: false }, { found: "yes" }, { found: [] }, { found: { x: 1 } }, { opened: {} }, { cancelled: {} }];
  for (const [id, ok] of none.entries()) {
    port.postMessage({ t: "open_link", id, card: "msg_1", revision: 7, url: "https://a.example" });
    await settle();
    frames.deliver(FRAME, { t: "result", id, ok });
    assert.equal(bar.hidden, true, JSON.stringify(ok));
    // Nor is a second word taken on it.
    frames.deliver(FRAME, { t: "result", id, ok: { found: {} } });
    assert.equal(bar.hidden, true, JSON.stringify(ok));
  }
  await settle();
  assert.deepEqual(heard.map(({ ok, refusal }) => ok ?? refusal.class), none.map((ok) => (ok && typeof ok === "object" && Object.keys(ok).includes("refused") ? ok : "corrupt")));
  port.close();
});

test("a link nobody answered for in time is let go, whether the home was slow or its person", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  assert.ok(LINK_MS < 30_000, "its page is still waiting");
  const { frames, bar, show, load } = managed();
  const { port, heard } = load();
  show();
  await settle();
  heard.length = 0;
  const link = async (id: number) => {
    port.postMessage({ t: "open_link", id, card: "msg_1", revision: 7, url: "https://a.example" });
    await settle();
  };
  await link(1);
  t.mock.timers.tick(LINK_MS - 1);
  await settle();
  assert.deepEqual(heard, []);
  t.mock.timers.tick(1);
  await settle();
  assert.deepEqual(heard.splice(0), [{ t: "result", id: 1, ok: { cancelled: {} } }]);
  frames.deliver(FRAME, { t: "result", id: 1, ok: { found: {} } });
  await settle();
  assert.deepEqual([bar.hidden, heard], [true, []]);
  await link(2);
  frames.deliver(FRAME, { t: "result", id: 2, ok: { found: {} } });
  assert.equal(bar.hidden, false);
  t.mock.timers.tick(LINK_MS);
  await settle();
  assert.deepEqual([bar.hidden, heard], [true, [{ t: "result", id: 2, ok: { cancelled: {} } }]]);
  port.close();
});

test("a link is asked about only while its person sees who asks, and while the home is there", async () => {
  const rect = { x: 0, y: 0, width: 100, height: 100 };
  const ways: [string, (frames: Frames) => void][] = [
    ["hidden", (frames) => frames.place(FRAME, rect, false)],
    ["off the stage", (frames) => frames.place(FRAME, { ...rect, x: 900 }, true)],
    ["covered whole", (frames) => frames.place(FRAME, rect, true, "desk", [{ x: -5, y: 0, width: 200, height: 100 }])],
    ["covered by two halves", (frames) => frames.place(FRAME, rect, true, "desk", [{ x: 0, y: 0, width: 50, height: 100 }, { x: 50, y: 0, width: 50, height: 100 }])],
    ["closed", (frames) => frames.close(FRAME)],
    ["ended by the home", (frames) => frames.deliver(FRAME, { t: "closed" })],
    ["the socket lost", (frames) => frames.lost()],
  ];
  for (const [why, way] of ways) {
    for (const shown of [false, true]) {
      const { frames, bar, show, load } = managed();
      const { port, heard } = load();
      show();
      port.postMessage({ t: "open_link", id: 1, card: "msg_1", revision: 7, url: "https://a.example" });
      await settle();
      if (shown) frames.deliver(FRAME, { t: "result", id: 1, ok: { found: {} } });
      assert.equal(bar.hidden, !shown);
      way(frames);
      assert.equal(bar.hidden, true, why);
      // The home's word comes too late, and is not kept for when the frame is seen again.
      frames.deliver(FRAME, { t: "result", id: 1, ok: { found: {} } });
      show();
      assert.equal(bar.hidden, true, why);
      await settle();
      if (!/closed|ended/.test(why)) assert.deepEqual(heard.filter(({ t }) => t === "result"), [{ t: "result", id: 1, ok: { cancelled: {} } }], why);
      frames.closeAll();
    }
  }
});

test("a frame covered in part is seen, and one covered whole asks its person for nothing", async () => {
  const { frames, sent, load } = managed();
  const { port, heard } = load();
  const rect = { x: 0, y: 0, width: 100, height: 100 };
  const card = (id: number) => ({ t: "card", id, acts: [{ card: "msg_1", act: "dismiss" }] });
  frames.place(FRAME, rect, true, "desk", [{ x: 0, y: 0, width: 100, height: 99 }]);
  port.postMessage(card(1));
  await settle();
  assert.equal(sent.length, 1);
  frames.place(FRAME, rect, true, "desk", [{ x: 0, y: 0, width: 100, height: 100 }]);
  // What covers it is what was said last, where nothing new is.
  frames.place(FRAME, rect, true);
  port.postMessage(card(2));
  port.postMessage({ t: "credential", id: 3, name: "key" });
  await settle();
  assert.equal(sent.length, 1);
  assert.deepEqual(heard.filter(({ t }) => t === "result").map(({ ok }) => ok), [{ cancelled: {} }, { saved: false }]);
  assert.deepEqual(heard.filter(({ on }) => on === "state").map(({ value }) => value), ["live", "frozen"]);
  port.close();
});

test("a frame whose person keeps closing its form for a secret asks no more", async () => {
  const { secrets, show, load } = managed();
  const { port, heard } = load();
  show();
  await settle();
  heard.length = 0;
  let id = 0;
  const ask = async (saved?: boolean) => {
    const before = secrets.length;
    port.postMessage({ t: "credential", id: id++, name: "key" });
    await settle();
    if (secrets.length > before) secrets.at(-1)?.end(saved);
    await settle();
    return secrets.length > before;
  };
  // One that could not be asked, over a card, and one that was stored, are no no's.
  for (const saved of [undefined, true, undefined]) assert.equal(await ask(saved), true);
  for (let closed = 0; closed < CREDENTIAL_ASKS; closed++) assert.equal(await ask(false), true);
  for (let more = 0; more < 20; more++) assert.equal(await ask(true), false);
  assert.deepEqual(heard.map(({ ok }) => ok.saved), [false, true, false, ...Array(CREDENTIAL_ASKS + 20).fill(false)]);
  port.close();
});

test("what a port carries and JSON does not is no message, however it is dressed", async () => {
  const put = { t: "put", id: 1, key: "k", value: null as unknown, base: 0, send: false };
  const loop: Json = {};
  loop.self = loop;
  // Fifty lists, each twice in the next: a few bytes on a port, and more than there is room for written out.
  let twice: unknown = [];
  for (let deep = 0; deep < 50; deep++) twice = [twice, twice];
  const hole = [1, 2, 3];
  delete hole[1];
  const named = Object.assign([1, 2], { more: 3 });
  // As many names as places, so that counting them alone would not tell.
  const both = Object.assign([1, 2, 3], { more: 4 });
  delete both[1];
  const nested = (deep: number) => {
    let value: unknown = 1;
    for (let at = 0; at < deep; at++) value = at % 2 ? { a: value } : [value];
    return value;
  };
  // One text many times over: little to carry, and too long to write out.
  const long = "x".repeat(2 ** 20);
  const none = [named, both, [named], nested(64), nested(20_000), Array(1000).fill(long), undefined, Number.NaN, Number.POSITIVE_INFINITY, 1n, new Date(0), new Map(), new Uint8Array(2), loop, hole, new Array(4e9), { a: undefined }, [{ a: [Number.NaN] }], "\ud800", { "\udc00": 1 }, twice];
  for (const value of none) {
    assert.equal(readFromFrame({ ...put, value }), undefined);
    assert.equal(readFromFrame({ t: "tell", value }), undefined);
    assert.equal(readFromFrame({ t: "invoke", id: 1, ref: "r:local.http:2.0.4", fn: "api#fetch", args: { value } }), undefined);
  }
  for (const value of [null, 0, -1.5, "é😀", [], {}, [[{ a: [null, true] }]], nested(63), Array(200).fill("x")]) assert.ok(readFromFrame({ ...put, value }));
  const change = (set: unknown) => ({ t: "card", id: 1, acts: [{ card: "msg_1", act: "change", set, base: 1 }] });
  for (const set of [{ title: 7 }, { text: null }, { title: ["a"] }, { title: "a", text: { b: 1 } }, {}]) assert.equal(readFromFrame(change(set)), undefined);
  for (const set of [{ title: "" }, { text: "b" }, { params: 0.75 }, { title: "a", text: "b", params: null }]) assert.ok(readFromFrame(change(set)));

  // Over a real port, as a page would send it.
  const { sent, load } = managed();
  const { port, heard } = load();
  port.postMessage({ ...put, value: { at: undefined } });
  port.postMessage({ ...put, id: 2, value: twice });
  port.postMessage({ ...put, id: 3, value: named });
  port.postMessage({ ...put, id: 4, value: nested(1_000) });
  await settle();
  assert.deepEqual([sent, heard.map(({ id, refusal }) => [id, refusal.reason])], [[], [1, 2, 3, 4].map((id) => [id, "malformed"])]);
  port.close();
});

test("only a stream that is read is let go, and one the home ended is read no more", async () => {
  const { frames, sent, load } = managed();
  const { port, heard } = load();
  const sub = (id: number) => port.postMessage({ t: "sub", id, stream: "frame.state", subject: null });
  sub(1);
  port.postMessage({ t: "invoke", id: 2, ref: "r:local.http:2.0.4", fn: "api#fetch", args: {} });
  sub(3);
  await settle();
  // A run may say that something of its own ended: it is a run's event, and the run goes on.
  frames.deliver(FRAME, { t: "event", id: 2, event: { type: "ended" } });
  frames.deliver(FRAME, { t: "event", id: 1, event: { type: "ended" } });
  frames.deliver(FRAME, { t: "event", id: 1, event: { type: "snapshot" } });
  frames.deliver(FRAME, { t: "event", id: 9, event: { type: "snapshot" } });
  for (const id of [1, 2, 9, 3, 3]) port.postMessage({ t: "unsub", id });
  await settle();
  assert.deepEqual(sent.slice(3).map(([, msg]) => msg), [{ t: "unsub", id: 3 }]);
  assert.deepEqual(heard.splice(0).map(({ id }) => id), [2, 1]);
  frames.lost();
  await settle();
  assert.deepEqual(heard.map(({ id, refusal }) => [id, refusal.class]), [[2, "uncertain"]]);
  port.close();
});

test("a frame that begins above or left of the stage is cut at its edge", () => {
  const { frames, load } = managed();
  const { frame, port } = load();
  for (const [rect, style] of [
    [{ x: -50, y: 10, width: 200, height: 100 }, { left: "0px", top: "10px", width: "150px", height: "100px" }],
    [{ x: 10, y: -40, width: 200, height: 100 }, { left: "10px", top: "0px", width: "200px", height: "60px" }],
    [{ x: -50, y: -40, width: 2000, height: 2000 }, { left: "0px", top: "0px", width: "800px", height: "600px" }],
  ] as const) {
    frames.place(FRAME, rect, true);
    assert.deepEqual([frame.hidden, frame.style], [false, style]);
  }
  frames.place(FRAME, { x: -200, y: 0, width: 200, height: 100 }, true);
  assert.equal(frame.hidden, true);
  port.close();
});

test("a frame is covered by all that is over it together, and seen while any of it is bare", async () => {
  const { frames, load } = managed();
  const { port, heard } = load();
  const state = async (covered: { x: number; y: number; width: number; height: number }[]) => {
    frames.place(FRAME, { x: 0, y: 0, width: 100, height: 60 }, true, "desk", covered);
    await settle();
    return heard.filter(({ on }) => on === "state").at(-1)?.value;
  };
  const rect = (x: number, y: number, width: number, height: number) => ({ x, y, width, height });
  const third = 100 / 3;
  for (const whole of [
    [rect(0, 0, 100, 60)],
    [rect(0, 0, 50, 60), rect(50, 0, 50, 60)],
    [rect(0, 30, 100, 30), rect(0, 0, 100, 30)],
    [rect(-10, -10, 60, 45), rect(40, -10, 80, 45), rect(-10, 30, 60, 50), rect(40, 30, 80, 50)],
    // A ring, and what fills it.
    [rect(0, 0, 100, 10), rect(0, 50, 100, 10), rect(0, 0, 10, 60), rect(90, 0, 10, 60), rect(10, 10, 80, 40)],
    [rect(0, 0, third, 60), rect(third, 0, third, 60), rect(third + third, 0, third, 60)],
    // The second begins a hair past where the first ends, by how fractions are counted.
    [rect(0, 0, 0.3, 60), rect(0.1 + 0.2, 0, 100, 60)],
    [rect(0, 0, 50, 60), rect(50.09, 0, 60, 60)],
    // A seam of 0.06, beside one rect, and beside what is the same cut in two, in three and in a grid.
    [rect(0, 0, 50, 60), rect(50.06, 0, 50, 60)],
    [rect(0, 0, 50, 60), rect(50.06, 0, 50, 30), rect(50.06, 30, 50, 30)],
    [rect(0, 0, 50, 25), rect(0, 25, 50, 35), rect(50.06, 0, 50, 10), rect(50.06, 10, 50, 30), rect(50.06, 40, 50, 20)],
    [rect(0, 0, 25, 30), rect(25, 0, 25, 30), rect(0, 30, 25, 30), rect(25, 30, 25, 30), rect(50.06, 0, 25, 30), rect(75.06, 0, 25, 30), rect(50.06, 30, 25, 30), rect(75.06, 30, 25, 30)],
    // Two seams apart are two, and each is a hair's.
    [rect(0, 0, 30, 60), rect(30.06, 0, 30, 60), rect(60.12, 0, 40, 60)],
    // Four that meet at a point, each a hair short of the next.
    [rect(0, 0, 50, 30), rect(50 + 1e-9, 0, 50, 30), rect(0, 30 + 1e-9, 50, 30), rect(50 + 1e-9, 30 + 1e-9, 50, 30)],
    // What is beside the frame takes nothing from it, and adds nothing to it.
    [rect(200, 0, 10, 60), rect(0, 90, 100, 5), rect(0, 0, 100, 60)],
    [rect(-50, 0, 40, 60), rect(0, 0, 100, 60)],
    [rect(0, -50, 100, 40), rect(0, 0, 100, 60)],
  ]) {
    assert.equal(await state([]), "live");
    assert.equal(await state(whole), "frozen", JSON.stringify(whole));
  }
  for (const part of [
    [rect(0, 0, 50, 60), rect(51, 0, 49, 60)],
    // One strip, 0.18 wide, however it is cut: left by two rects, by four, and with one that is as good as none across it.
    [rect(0, 0, 50, 60), rect(50.18, 0, 50, 60)],
    [rect(0, 0, 50, 30), rect(0, 30, 50, 30), rect(50.18, 0, 50, 30), rect(50.18, 30, 50, 30)],
    [rect(50.09, 0, 0, 60), rect(0, 0, 50, 60), rect(50.18, 0, 50, 60)],
    // Cut into two pieces of 0.09 each by a line nobody sees, whichever is said first.
    [rect(50.09, 0, 1e-9, 60), rect(0, 0, 50, 60), rect(50.18, 0, 50, 60)],
    [rect(0, 0, 50, 60), rect(50.18, 0, 50, 60), rect(50.09, 0, 1e-9, 60)],
    // A dot in a corner, 0.18 each way.
    [rect(0, 0, 100, 59.82), rect(0.18, 0, 100, 60)],
    // Along the frame's length, cut in two at its middle by what covers all else.
    [rect(0, 0, 100, 29.91), rect(0, 30.09, 100, 30)],
    [rect(0, 0, 40, 29.91), rect(40, 0, 60, 29.91), rect(0, 30.09, 70, 30), rect(70, 30.09, 30, 30)],
    [rect(0, 0, 100, 10), rect(0, 50, 100, 10), rect(0, 0, 10, 60), rect(90, 0, 10, 60)],
    [rect(0, 0, 50, 30), rect(50, 30, 50, 30)],
    [rect(0, 0, 60, 60), rect(0, 0, 60, 60)],
    [rect(100, 60, -100, -60)],
  ]) {
    assert.equal(await state([rect(0, 0, 100, 60)]), "frozen");
    assert.equal(await state(part), "live", JSON.stringify(part));
  }
  port.close();
});

test("whether a frame is covered is the same however what covers it is cut up", async () => {
  const { frames, load } = managed();
  const { port, heard } = load();
  type Cover = { x: number; y: number; width: number; height: number };
  let seed = 7;
  const random = () => (seed = (seed * 48271) % 2147483647) / 2147483647;
  /** `rect` cut in two, again and again. The halves meet to the last digit, being counted in 64ths. */
  const cut = (rect: Cover, times: number): Cover[] => {
    if (times === 0) return [rect];
    const wide = random() < 0.5;
    const at = Math.max(1, Math.floor(random() * (wide ? rect.width : rect.height) * 64)) / 64;
    if (at >= (wide ? rect.width : rect.height)) return [rect];
    const two = wide
      ? [{ ...rect, width: at }, { ...rect, x: rect.x + at, width: rect.width - at }]
      : [{ ...rect, height: at }, { ...rect, y: rect.y + at, height: rect.height - at }];
    return two.flatMap((half) => cut(half, times - 1));
  };
  const seen = async (covered: Cover[]) => {
    frames.place(FRAME, { x: 0, y: 0, width: 100, height: 60 }, true, "desk", covered);
    await settle();
    return heard.filter(({ on }) => on === "state").at(-1)?.value;
  };
  // Seams of 1/16 are thinner than a hair, and those of 1/8 are not.
  for (const [gap, state] of [[1 / 16, "frozen"], [1 / 8, "live"]] as const) {
    for (const whole of [
      [{ x: 0, y: 0, width: 50, height: 60 }, { x: 50 + gap, y: 0, width: 50, height: 60 }],
      [{ x: 0, y: 0, width: 100, height: 20 }, { x: 0, y: 20 + gap, width: 100, height: 40 }],
    ]) {
      assert.equal(await seen(whole), state);
      for (let tries = 0; tries < 25; tries++) {
        const pieces = whole.flatMap((rect) => cut(rect, 3)).sort(() => random() - 0.5);
        assert.equal(await seen(pieces), state, JSON.stringify(pieces));
      }
    }
  }
  port.close();
});
