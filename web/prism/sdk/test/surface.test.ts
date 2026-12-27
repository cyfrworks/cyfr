// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Every member of `window.cyfr` but its streams: what each sends, what each
// answer comes to, and what is refused in the page. What the shipped wire
// (tests/fixtures/tincture_wire.json) says of each is what holds it.

import assert from "node:assert/strict";
import { test } from "node:test";

import { type Act, type Cyfr, EVENTS, type Page } from "../src/cyfr.ts";
import { CANVAS, FRAME, type Json, THREAD, canvas, fixture, framed, page, settle } from "./page.ts";

const wire = fixture("tests/fixtures/tincture_wire.json");
const shell: Json[] = wire.shell;
const told: Json[] = wire.canvas.to_frame.valid.map(({ message }: Json) => message);
/** An answer of the wire's, `{call, outcome, …}`, as the home gives it. */
const okOf = ({ call: _call, outcome, ...more }: Json) => ({ [outcome]: more });
const answered = ({ call: _call, ...answer }: Json) => answer;

test("the surface is the whole of what a shipped page may call, and its values are read and never written", async () => {
  const { cyfr, kernel } = framed({ canvas: CANVAS, thread: THREAD, subject: { kind: "file", id: "trips/lisbon.png" } });
  assert.deepEqual(Object.keys(cyfr).sort(), [
    "action", "canvas", "card", "close", "credential", "frame", "invoke", "links", "on", "open", "openLink", "prefs", "public", "put",
    "ready", "request", "settings", "show", "stream", "subject", "tell", "thread", "title",
  ]);
  assert.deepEqual([cyfr.frame, cyfr.public, cyfr.canvas, cyfr.thread, cyfr.subject], [FRAME, null, CANVAS, THREAD, { kind: "file", id: "trips/lisbon.png" }]);
  for (const name of ["canvas", "thread", "subject"] as const) assert.ok(Object.isFrozen(cyfr[name]));
  kernel.close();
  const bare = framed();
  assert.deepEqual([bare.cyfr.canvas, bare.cyfr.thread, bare.cyfr.subject], [null, null, null]);
  bare.kernel.close();
});

test("each canvas the wire opens is read as it stands", async () => {
  for (const { reply } of [...wire.canvas.handshake.valid, ...wire.shared.handshake.valid] as Json[]) {
    const { thread = null, prefs, appearance, person } = reply.canvas;
    const given = { ...(prefs ? { prefs } : {}), appearance, person };
    const { cyfr, kernel } = framed({ canvas: given, thread });
    assert.deepEqual([cyfr.canvas, cyfr.thread], [given, thread]);
    kernel.close();
  }
});

test("links are found where the shipped vector says they stand", () => {
  const { cyfr, kernel } = framed();
  const { texts } = fixture("tests/fixtures/prose_links.json");
  assert.ok(texts.length > 10);
  for (const { why, text, links } of texts) {
    assert.deepEqual(cyfr.links(text), links, why);
    for (const { url, start, end } of cyfr.links(text)) assert.equal(text.slice(start, end), url, why);
  }
  assert.deepEqual([cyfr.links("https://a.example \ud800"), cyfr.links(7 as unknown as string)], [[], []]);
  kernel.close();
});

/** What a page calls to send `message` of the wire's shell, and what the kernel then hears. */
function asCalled(cyfr: Cyfr, { verb, args }: Json): { made: unknown; hears: Json } | undefined {
  const { call: _call, ...rest } = args;
  switch (verb) {
    case "ready":
    case "close":
      return { made: cyfr[verb as "ready"](), hears: { t: "verb", verb, args: {} } };
    case "title":
      return { made: cyfr.title(args.title), hears: { t: "verb", verb, args } };
    case "settings":
      return { made: cyfr.settings(args.page, args.ref), hears: { t: "verb", verb, args } };
    case "show":
      return { made: cyfr.show(args.file), hears: { t: "verb", verb, args } };
    case "open":
      if ("card" in args) return { made: cyfr.openLink(args.card, args.revision, args.url), hears: { t: "open_link", ...rest } };
      return { made: cyfr.open(args.ref, args.subject), hears: { t: "verb", verb, args: rest } };
    case "card":
      return { made: cyfr.card(args.acts), hears: { t: "card", acts: args.acts } };
    case "prefs":
      return { made: cyfr.prefs(args.document), hears: { t: "prefs", document: args.document, base: CANVAS.prefs.revision } };
    case "request":
      return { made: cyfr.request(args.operation, args.args), hears: { t: "request", operation: args.operation, args: args.args } };
    case "credential":
      return { made: cyfr.credential(args.name), hears: { t: "credential", name: args.name } };
  }
  return undefined;
}

test("what a shipped page asks of the screen goes to the kernel as it was asked", async () => {
  const seen = new Set<string>();
  for (const message of shell) {
    // Only an app asks for an operation, and only a canvas for the rest.
    const made = message.verb === "request" ? framed() : await canvas();
    const called = asCalled(made.cyfr, message.message);
    if (called) {
      seen.add(message.verb);
      void Promise.resolve(called.made).catch(() => {});
      const [{ id, ...heard } = {}] = await made.said();
      assert.deepEqual(heard, called.hears);
      assert.equal(typeof id, message.verb === "open" || !["ready", "close", "title", "settings", "show"].includes(message.verb) ? "number" : "undefined");
    }
    made.kernel.close();
  }
  // The others are the shell's own: what a page does of itself, and never by a member of `cyfr`.
  assert.deepEqual([...new Set(shell.map(({ verb }) => verb as string))].filter((verb) => !seen.has(verb)), ["failed", "key", "denied"]);
});

test("what the wire refuses of a page is refused in it, and nothing is sent", async () => {
  let refused = 0;
  for (const { why, message } of wire.shell_invalid as Json[]) {
    const args = message.args;
    // Those a page can ask with a call of its own: the others are wrong in what the SDK writes itself.
    if (!["card", "prefs", "request"].includes(message.verb) || !args || (message.verb === "card" && !("acts" in args)) || (message.verb === "prefs" && !("document" in args)) || (message.verb === "request" && !("args" in args))) continue;
    if (/\bcall\b|carrying|sentence|revision of their own/.test(why) && !/^an answer|^a dismissal/.test(why)) continue;
    const made = message.verb === "request" ? framed() : await canvas();
    await assert.rejects(Promise.resolve(asCalled(made.cyfr, message)?.made), { code: "invalid_argument" }, why);
    assert.deepEqual(await made.said(), [], why);
    made.kernel.close();
    refused++;
  }
  assert.ok(refused >= 30, `${refused} of the wire's`);
  const { cyfr, said, kernel } = framed();
  for (const wrong of [
    () => cyfr.open("r:local.markets"),
    () => cyfr.open("https://example.com/"),
    () => cyfr.open("t:local.pictures", { kind: "url", id: "x" } as never),
    () => cyfr.open("t:local.pictures", { kind: "file", id: "<script>" }),
    () => cyfr.openLink("-x", 7, "https://example.com"),
    () => cyfr.openLink("msg_1", -1, "https://example.com"),
    () => cyfr.openLink("msg_1", 7, ""),
    () => cyfr.credential(""),
    () => cyfr.action("", {}),
    () => cyfr.action("refresh", [] as never),
    () => cyfr.invoke("r:local.http:2.0.4", "api#fetch", { n: 1n }),
  ]) {
    await assert.rejects(wrong(), { code: "invalid_argument" }, wrong.toString());
  }
  for (const name of wire.function_names.invalid) await assert.rejects(cyfr.invoke("r:local.http:2.0.4", name), { code: "invalid_argument" }, name);
  assert.deepEqual(await said(), []);
  for (const name of wire.function_names.valid) void cyfr.invoke("r:local.http:2.0.4", name).catch(() => {});
  assert.deepEqual((await said()).map(({ fn }) => fn), wire.function_names.valid);
  kernel.close();
});

test("each answer of the wire's comes to what it says, by the number of its call", async () => {
  const asks: Json = {
    card: (cyfr: Cyfr) => cyfr.card([{ card: "msg_1", act: "dismiss" }]),
    prefs: (cyfr: Cyfr) => cyfr.prefs({ widgets: {} }),
    opened: (cyfr: Cyfr) => cyfr.open("t:local.weather-lookup"),
    decided: (cyfr: Cyfr) => cyfr.request("schedule.create", {}),
  };
  const answers = told.filter(({ verb }) => verb in asks);
  assert.ok(answers.length > 15);
  for (const { verb, args } of answers) {
    const made = verb === "decided" ? framed() : await canvas();
    // Answers find their own call, in whatever order they come.
    const [first, second] = [asks[verb](made.cyfr), asks[verb](made.cyfr)];
    const [one, two] = await made.said();
    await made.say({ t: "result", id: two?.id, ok: okOf(args) });
    await made.say({ t: "result", id: one?.id, refusal: { class: "not_found", reason: "gone", message: "Gone.", stage: "handler" } });
    assert.deepEqual([await second, await first], [answered(args), { outcome: "refused", reason: "not_found" }], JSON.stringify(args));
    made.kernel.close();
  }
});

test("what nobody answers in half a minute is uncertain, and never asked again", async () => {
  const made = await canvas();
  const asked = [
    made.cyfr.card([{ card: "msg_1", act: "dismiss" }]),
    made.cyfr.prefs({}),
    made.cyfr.open("t:local.a"),
    made.cyfr.openLink("msg_1", 1, "https://a.example"),
  ];
  const put = made.cyfr.put("draft", 1, { base: 0 });
  assert.equal((await made.said()).length, 5);
  let over = 0;
  for (const one of [...asked, put]) void one.then(() => over++);
  made.pass(29_999);
  await settle();
  assert.equal(over, 0);
  made.pass(1);
  assert.deepEqual(await Promise.all(asked), Array(4).fill({ outcome: "refused", reason: "uncertain" }));
  assert.deepEqual(await put, { outcome: "unknown" });
  assert.deepEqual(await made.said(), []);
  made.kernel.close();

  // An answer nobody can read says nothing of what was done.
  const other = await canvas();
  for (const ok of [null, {}, { accepted: {}, refused: {} }, "accepted"]) {
    const sent = other.cyfr.card([{ card: "msg_1", act: "dismiss" }]);
    const [one] = await other.said();
    await other.say({ t: "result", id: one?.id, ok });
    assert.deepEqual(await sent, { outcome: "refused", reason: "uncertain" });
  }
  other.kernel.close();
});

test("a request waits for its person as long as they take, and says which it is once they are asked", async () => {
  const { cyfr, pass, say, said, kernel } = framed();
  const { args } = told.find(({ verb }) => verb === "requested") as Json;
  const request = cyfr.request("schedule.create", { name: "digest" });
  const [{ id } = {}] = await said();
  pass(29_000);
  await say({ t: "event", id, event: { requested: args.request } });
  assert.equal(await request.requested, args.request);
  pass(9 * 60_000);
  await say({ t: "result", id, ok: { approved: {} } });
  assert.deepEqual(await request, { outcome: "approved" });

  // Decided without them, there is none to name; and a person who never answers leaves it uncertain.
  const refused = cyfr.request("schedule.create");
  await say({ t: "result", id: (await said())[0]?.id, refusal: { class: "forbidden", reason: "not_requestable", message: "No.", stage: "surface" } });
  assert.deepEqual([await refused.requested, await refused], [null, { outcome: "refused", reason: "forbidden" }]);
  const left = cyfr.request("schedule.create");
  await say({ t: "event", id: (await said())[0]?.id, event: { requested: "req_1" } });
  pass(10 * 60_000);
  assert.deepEqual(await left, { outcome: "refused", reason: "uncertain" });
  const wrong = cyfr.request("Schedule Create");
  assert.equal(await wrong.requested, null);
  await assert.rejects(wrong, { code: "invalid_argument" });
  kernel.close();
});

test("a canvas asks for no operation, and no other page writes cards or preferences", async () => {
  const made = await canvas();
  const request = made.cyfr.request("schedule.create");
  assert.deepEqual([await request, await request.requested], [{ outcome: "cancelled" }, null]);
  assert.deepEqual(await made.said(), []);
  made.kernel.close();
  const app = framed();
  assert.deepEqual([await app.cyfr.card([{ card: "msg_1", act: "dismiss" }]), await app.cyfr.prefs({})], [{ outcome: "cancelled" }, { outcome: "cancelled" }]);
  assert.deepEqual(await app.said(), []);
  app.kernel.close();
  // Which a page is comes with its port; one that gets none does nothing.
  const { cyfr, pass } = page();
  const asked = [cyfr.request("schedule.create"), cyfr.card([{ card: "msg_1", act: "dismiss" }]), cyfr.open("t:local.a")];
  const put = cyfr.put("draft", 1, { base: 0 });
  void put.catch(() => {});
  pass(30_000);
  assert.deepEqual(await Promise.all(asked), Array(3).fill({ outcome: "cancelled" }));
  await assert.rejects(put, { code: "no_frame" });
});

test("a put is written once, at the revision its page read, and answered as the wire says", async () => {
  const made = framed();
  const { from_frame, to_frame } = wire.state;
  const puts = (from_frame as Json[]).filter(({ type }) => type === "put");
  const answers = (to_frame as Json[]).filter(({ type }) => type === "saved" || type === "refused");
  assert.deepEqual([...new Set(answers.map(({ reason }) => reason).filter(Boolean))].sort(), [...wire.state.put_refusals].sort());
  for (const [nth, { v: _v, type, call: _call, ...answer }] of answers.entries()) {
    const { key, value, base, send } = puts[nth % puts.length] as Json;
    const put = made.cyfr.put(key, value, send ? { base, send } : { base });
    const sent = await made.said();
    assert.deepEqual(sent, [{ t: "put", id: sent[0]?.id, key, value, base, send }]);
    await made.say({ t: "result", id: sent[0]?.id, ok: { [type]: answer } });
    assert.deepEqual(await put, { outcome: type, ...answer });
  }
  // Its answer lost with the socket, it may have been kept: it is not sent again.
  const lost = made.cyfr.put("draft", 1, { base: 0 });
  await made.say({ t: "result", id: (await made.said())[0]?.id, refusal: { class: "uncertain", reason: "answer_lost", message: "Lost.", stage: "surface" } });
  assert.deepEqual([await lost, await made.said()], [{ outcome: "unknown" }, []]);
  // What was put is the value as it stood at the call, whatever its page does to it since.
  const value = { days: 4 };
  void made.cyfr.put("draft", value, { base: 0 });
  value.days = 5;
  assert.deepEqual((await made.said())[0]?.value, { days: 4 });
  made.kernel.close();
});

test("a key, a value and a base outside their bounds are never sent", async () => {
  const { cyfr, said, kernel } = framed();
  const outcome = async (key: string, value: unknown) => (await cyfr.put(key, value, { base: 0 })) as Json;
  for (const key of ["", "a b", "é", "k".repeat(129), "a%2e", "a\n"]) assert.deepEqual(await outcome(key, 1), { outcome: "refused", reason: "invalid_argument" }, key);
  assert.deepEqual(await outcome("k", "x".repeat(3071)), { outcome: "refused", reason: "too_big" });
  // It is bytes that are counted, and not characters.
  assert.deepEqual(await outcome("k", "é".repeat(1536)), { outcome: "refused", reason: "too_big" });
  await assert.rejects(cyfr.tell("x".repeat(3071)), { code: "too_big" });
  const loop: Json = {};
  loop.self = loop;
  for (const value of [undefined, Number.NaN, 1n, () => 1, Symbol("x"), loop, [1, , 2], { at: new Date(0) }, { a: undefined }, "\ud800", new Map()]) {
    await assert.rejects(cyfr.put("k", value, { base: 0 }), { code: "invalid_argument" });
    await assert.rejects(cyfr.tell(value), { code: "invalid_argument" });
  }
  for (const options of [undefined, {}, { base: -1 }, { base: 1.5 }, { base: 0, send: "yes" }]) await assert.rejects(cyfr.put("k", 1, options as never), { code: "invalid_argument" });
  await assert.rejects(cyfr.put(7 as never, 1, { base: 0 }), { code: "invalid_argument" });
  assert.deepEqual(await said(), []);
  for (const key of ["k".repeat(128), "card:3/title", "A_b.c-9"]) void cyfr.put(key, "x".repeat(3070), { base: 0 });
  await cyfr.tell("x".repeat(3070));
  assert.equal((await said()).length, 4);
  kernel.close();
});

test("every value the shipped shapes take is carried as it is", async () => {
  const { cyfr, said, kernel } = framed();
  const shapes = fixture("tests/fixtures/canvas_shape.json");
  const values: unknown[] = [...shapes.shapes.valid.map(({ fixture }: Json) => fixture), ...shapes.values.flatMap(({ valid }: Json) => valid)];
  const small = values.filter((value) => JSON.stringify(value).length <= 1000);
  assert.ok(small.length > 20);
  for (const value of small) {
    void cyfr.put("k", value, { base: 0 });
    void cyfr.tell(value);
  }
  const heard = await said();
  assert.deepEqual(heard.map(({ value }) => value), small.flatMap((value) => [value, value]));
  kernel.close();
});

test("preferences are written over those the canvas holds, and move only forward", async () => {
  const { cyfr, say, said, kernel } = await canvas();
  const seen: unknown[] = [];
  cyfr.on("canvas", (value) => seen.push((value as Json).prefs.revision));
  const saved = cyfr.prefs({ widgets: { runs: { on: false } } });
  const document = { widgets: { runs: { on: false } }, canvas: {} };
  const [one] = await said();
  await say({ t: "result", id: one?.id, ok: { saved: { document, revision: 4 } } });
  assert.deepEqual(await saved, { outcome: "saved", document, revision: 4 });
  assert.deepEqual(cyfr.canvas?.prefs, { document, revision: 4 });
  void cyfr.prefs({});
  assert.equal((await said())[0]?.base, 4);
  // The screen turned light, told with preferences older than these.
  await say({ t: "told", on: "canvas", value: { appearance: { ...CANVAS.appearance, mode: "light" }, prefs: { document: {}, revision: 2 } } });
  assert.deepEqual([cyfr.canvas?.appearance.mode, cyfr.canvas?.prefs?.revision, cyfr.canvas?.person], ["light", 4, CANVAS.person]);
  assert.deepEqual(seen, [3, 4, 4]);
  kernel.close();
  // A shared thread's canvas has none, of nobody.
  const shared = await canvas({ canvas: { appearance: CANVAS.appearance, person: CANVAS.person }, thread: { ...THREAD, kind: "shared" } });
  assert.deepEqual(await shared.cyfr.prefs({}), { outcome: "cancelled" });
  shared.kernel.close();
});

test("a page hears of its screen from what stands now, until it stops listening", async () => {
  const { cyfr, say, kernel } = await canvas();
  const of: Json = { installed: "tinctures", posture: "posture", covered: "rects", state: "state" };
  for (const { verb, args } of told.filter(({ verb }) => verb in of)) {
    const value = args[of[verb]];
    await say({ t: "told", on: verb, value });
    const heard: unknown[] = [];
    const off = cyfr.on(verb, (value) => heard.push(value));
    await settle();
    assert.deepEqual(heard, [value]);
    await say({ t: "told", on: verb, value });
    off();
    await say({ t: "told", on: verb, value });
    assert.equal(heard.length, 2);
  }
  const subjects: unknown[] = [];
  cyfr.on("subject", (value) => subjects.push(value));
  const { args } = told.find(({ verb }) => verb === "subject") as Json;
  for (const value of [args, { kind: "url", id: "x" }]) await say({ t: "told", on: "subject", value });
  assert.deepEqual([subjects, cyfr.subject], [[args], args]);
  // One that throws keeps the next from nothing, and what is no event is heard by nobody.
  const said: unknown[] = [];
  const log = console.error;
  console.error = (why) => said.push(why);
  cyfr.on("posture", () => { throw new Error("mine"); });
  cyfr.on("posture", (value) => said.push(value));
  await settle();
  console.error = log;
  assert.deepEqual(said.map(String), ["Error: mine", "hand"]);
  await say({ t: "told", on: "constructor", value: 1 });
  for (const wrong of [["frozen", () => {}], ["state", null]]) assert.throws(() => cyfr.on(...(wrong as ["state", () => void])), TypeError);
  assert.equal(EVENTS.length, 6);
  kernel.close();
});

test("a secret is asked for once at a time, and its page learns only whether one was stored", async () => {
  const { cyfr, say, said, kernel } = framed();
  const asked = cyfr.credential("weather-api");
  await assert.rejects(cyfr.credential("other"), { code: "pending" });
  const [one] = await said();
  assert.deepEqual(one, { t: "credential", id: one?.id, name: "weather-api" });
  await say({ t: "result", id: one?.id, ok: { saved: true } });
  assert.deepEqual(await asked, { saved: true });
  const again = cyfr.credential("weather-api");
  await say({ t: "result", id: (await said())[0]?.id, ok: { saved: false } });
  assert.deepEqual(await again, { saved: false });
  kernel.close();
});

test("an action is what its manifest names, and comes back as what it returned", async () => {
  const { cyfr, say, said, kernel } = framed();
  const acted = cyfr.action("refresh", { days: 2 });
  const [one] = await said();
  assert.deepEqual(one, { t: "action", id: one?.id, name: "refresh", args: { days: 2 } });
  await say({ t: "result", id: one?.id, ok: [1, 2] });
  assert.deepEqual(await acted, [1, 2]);
  kernel.close();
});

test("a page that declared a light and a dark look wears its person's, and one that declared one keeps it", async () => {
  for (const [declared, worn] of [["light dark", "dark"], ["dark", undefined], ["normal", undefined]] as const) {
    let parsed = () => {};
    const root = { style: {} as Json };
    const document = { readyState: "loading", documentElement: root, addEventListener: (_type: string, run: () => void) => void (parsed = run) };
    const { say, kernel } = framed({ canvas: CANVAS }, { document, getComputedStyle: () => ({ colorScheme: root.style.colorScheme ?? declared }) } as unknown as Partial<Page>);
    assert.equal(root.style.colorScheme, undefined);
    document.readyState = "interactive";
    parsed();
    assert.equal(root.style.colorScheme, worn, declared);
    await say({ t: "told", on: "canvas", value: { appearance: { ...CANVAS.appearance, mode: "light" } } });
    assert.equal(root.style.colorScheme, worn && "light", declared);
    kernel.close();
  }
});

test("acts are sent as they were given", async () => {
  const { cyfr, said, kernel } = await canvas();
  const acts: Act[] = [
    { card: "msg_1", act: "answer", question: "0a1b", picked: [0, 7], words: "x".repeat(4096) },
    { card: "msg_2", act: "dismiss" },
    { card: "msg_3", act: "change", set: { params: { column: "next" } }, base: 0 },
  ];
  void cyfr.card(acts);
  assert.deepEqual((await said())[0]?.acts, acts);
  kernel.close();
});
