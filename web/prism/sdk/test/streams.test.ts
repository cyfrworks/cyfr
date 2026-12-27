// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A page's streams, held to what the shipped tinctures were made against:
// each message of tests/fixtures/tincture_wire.json is said to the SDK as
// the event of the stream it is of, and the page hears what it says it does.

import assert from "node:assert/strict";
import { test } from "node:test";

import type { StreamEvent, StreamHandle } from "../src/cyfr.ts";
import { type Json, canvas, fixture, framed, settle } from "./page.ts";

const wire = fixture("tests/fixtures/tincture_wire.json");
const cards = fixture("tests/fixtures/cards_stream.json");
/** A message of the wire's, as the event the port carries. */
const eventOf = ({ v: _v, sub: _sub, ...message }: Json) => message;
const of = (messages: Json[], sub: number) => messages.filter((message) => message.sub === sub).map(eventOf);

type Framed = ReturnType<typeof framed>;

/** Opens `name` on `made`'s page, and is told `messages` of it. */
async function read(made: Framed, name: string, messages: Json[]) {
  const heard: StreamEvent[] = [];
  const opened = made.cyfr.stream(name, null, (event) => heard.push(event));
  const [asked] = await made.said();
  assert.deepEqual(asked, { t: "sub", id: asked?.id, stream: name, subject: null });
  const tell = (event: Json) => made.say({ t: "event", id: asked?.id, event });
  for (const message of messages) await tell(message);
  return { opened, heard, tell, id: asked?.id as number };
}

test("a canvas's streams keep the delivery contract to the letter of the wire", async () => {
  const names: Json = { 1: "schedules.changes", 2: "runs.changes", 3: "runs.changes", 4: "runs.changes" };
  assert.equal(wire.delivery.heard.length, 4);
  for (const { sub, events, state, reopens } of wire.delivery.heard) {
    const made = await canvas();
    const { opened, heard } = await read(made, names[sub], of(wire.delivery.to_frame, sub));
    const handle = await opened;
    // When it opens again is the SDK's own to say.
    const timed = heard.map((event) => (event.event === "unavailable" ? { ...event, data: { retry_at: typeof (event.data as Json).retry_at === "string" && "retry_at" } } : event));
    assert.deepEqual([timed, handle.state], [events, state], `subscription ${sub}`);
    made.pass(1_000);
    assert.equal((await made.said()).some(({ t }) => t === "sub"), reopens, `subscription ${sub} opens again`);
    made.kernel.close();
  }
});

test("an open that gets no stream is refused as the wire says, and one that may come later as unavailable", async () => {
  for (const { why, answer, rejects } of wire.stream_rejections.cases) {
    const made = await canvas();
    const opened = made.cyfr.stream("runs.changes", null, () => {});
    const [asked] = await made.said();
    const refused = opened.then(
      () => assert.fail(why),
      (error: Json) => ({ class: error.code, message: error.message, ...(error.stage ? { stage: error.stage } : {}) }),
    );
    if (answer) await made.say({ t: "event", id: asked?.id, event: eventOf(answer) });
    else made.pass(30_000);
    assert.deepEqual(await refused, answer ? rejects : { ...rejects, message: "Your CYFR could not be reached." }, why);
    // One nobody answered is let go.
    assert.deepEqual(await made.said(), answer ? [] : [{ t: "unsub", id: asked?.id }], why);
    made.kernel.close();
  }
  // The kernel's own refusal is one as the home's is.
  const made = await canvas();
  const { opened, id } = await read(made, "system.cards", []);
  const refused = assert.rejects(opened, { code: "forbidden", stage: "may" });
  await made.say({ t: "result", id, refusal: { class: "forbidden", reason: "undeclared", message: "No.", stage: "may" } });
  await refused;
  made.kernel.close();
});

test("what a frame keeps is read on every frame, with the revision of its picture, and never anything older", async () => {
  const made = framed();
  const { opened, heard, tell } = await read(made, "frame.state", of(wire.state.to_frame, 1));
  const handle = await opened;
  const items = of(wire.state.to_frame, 1).filter(({ type }) => type === "event").map(({ data }) => data);
  const at = "2026-12-10T09:31:00.500000Z";
  assert.deepEqual(heard, [
    ...items.slice(0, 2).map((data) => ({ id: null, event: "frame.state", data, revision: data.revision, at: data.at })),
    { id: null, event: "snapshot", data: null, revision: 15, at },
    ...items.slice(2).map((data) => ({ id: null, event: "frame.state", data, revision: data.revision, at: data.at })),
  ]);
  heard.length = 0;
  // At or below the picture's revision, or the key's own last: it is held already.
  const item = (key: string, revision: number) => tell({ type: "event", stream: "frame.state", subject: null, id: null, data: { kind: "set", key, value: 1, revision } });
  await item("other", 15);
  await item("draft", 16);
  await item("draft", 18);
  assert.deepEqual(heard.map(({ revision }) => revision), [18]);
  // A fresh picture replaces it, whatever its revisions.
  await tell({ type: "resync" });
  await item("draft", 2);
  assert.deepEqual(heard.map(({ event, revision }) => [event, revision]), [["frame.state", 18], ["resync", null], ["frame.state", 2]]);
  assert.equal(handle.state, "live");

  // The picture of a scope that keeps nothing has a revision all the same.
  const empty = await read(made, "frame.state", of(wire.state.to_frame, 3));
  assert.deepEqual(empty.heard, [{ id: null, event: "snapshot", data: null, revision: 21, at: "2026-12-10T09:34:00.500000Z" }]);
  made.kernel.close();
});

test("the cards of a thread are heard whole, as the stream's own vector has them", async () => {
  assert.deepEqual([cards.stream, cards.envelope.key], ["cards.changes", "id"]);
  for (const [name, { picture }] of Object.entries(cards.bindings) as [string, Json][]) {
    const made = await canvas();
    const sent = (picture as Json[]).map((data) => ({ type: "event", stream: "cards.changes", subject: null, id: null, data }));
    const { opened, heard, tell } = await read(made, "cards.changes", [{ type: "subscribed" }, ...sent, { type: "snapshot", at: "2026-12-05T09:42:00Z" }]);
    await opened;
    assert.equal(heard.length, picture.length + 1, name);
    assert.deepEqual(heard.slice(0, -1), (picture as Json[]).map((data) => ({ id: null, event: "cards.changes", data, revision: data.revision, at: data.at })), name);
    // A card heard before is no news, and one that changed is.
    const card = (picture as Json[]).find(({ kind }) => kind === "card") as Json;
    const say = (data: Json) => tell({ type: "event", stream: "cards.changes", subject: null, id: null, data });
    heard.length = 0;
    await say(card);
    await say({ ...card, revision: card.revision + 1 });
    assert.deepEqual(heard.map(({ data }) => (data as Json).kind), ["card"], name);
    made.kernel.close();
  }

  const made = await canvas();
  // The wire's own shared thread ends with a reset.
  const { opened, heard, id } = await read(made, "cards.changes", of(wire.shared.cards_changes, 1));
  const handle = await opened;
  const [card] = heard as [StreamEvent];
  assert.deepEqual(heard.splice(0).map(({ event, data }) => [event, (data as Json | null)?.kind]), [["cards.changes", "card"], ["cards.changes", "thread"], ["snapshot", undefined]]);
  // It is no item: the stream is let go and read again, once for all that changes at once, and its page hears a fresh picture.
  assert.deepEqual(cards.envelope.reread, ["reset"]);
  assert.deepEqual(await made.said(), [{ t: "unsub", id }]);
  made.pass(249);
  assert.deepEqual([await made.said(), handle.state, heard], [[], "live", []]);
  made.pass(1);
  const [again] = await made.said();
  assert.deepEqual([again?.t, again?.stream], ["sub", "cards.changes"]);
  // The same card at the same revision is news to a picture that begins anew.
  for (const event of [{ type: "subscribed" }, { type: "event", stream: "cards.changes", subject: null, id: null, data: card.data }, { type: "snapshot", at: "2026-12-10T09:31:01Z" }]) await made.say({ t: "event", id: again?.id, event });
  assert.deepEqual(heard.map(({ event }) => event), ["resync", "cards.changes", "snapshot"]);
  made.kernel.close();
});

test("a tell is heard by the page that listens, with nothing asked of the home for it", async () => {
  const made = framed();
  const heard: StreamEvent[] = [];
  const handle = await made.cyfr.stream("frame.told", null, (event) => heard.push(event));
  // As the shipped wire tells one: with who told it, and when.
  const { value, from, at, revision } = (wire.state.to_frame as Json[]).find(({ type, stream }) => type === "event" && stream === "frame.told")?.data;
  assert.ok(from && at && revision);
  await made.say({ t: "told", value, from, at, revision });
  await made.say({ t: "told", value });
  assert.deepEqual(await made.said(), []);
  assert.deepEqual(heard.slice(1), [
    { id: null, event: "told", data: { value, from, at }, revision, at },
    { id: null, event: "told", data: { value, from: null, at: null }, revision: null, at: null },
  ]);
  assert.deepEqual([heard[0]?.event, typeof heard[0]?.at], ["snapshot", "string"]);
  handle.close();
  await handle.closed;
  await made.say({ t: "told", value });
  assert.deepEqual([heard.length, handle.state], [3, "ended"]);
  assert.deepEqual(await made.said(), []);
  made.kernel.close();
});

test("a canvas out of sight reads nothing, and its streams open again with a resync", async () => {
  const made = framed({ canvas: {} });
  const heard: string[] = [];
  const opens: Promise<StreamHandle>[] = ["cards.changes", "frame.told"].map((name) => made.cyfr.stream(name, null, ({ event }) => heard.push(`${name} ${event}`)));
  // Until it is known to be in sight, it asks for nothing.
  assert.deepEqual(await made.said(), []);
  await made.say({ t: "told", on: "state", value: "live" });
  const [first] = await made.said();
  await made.say({ t: "event", id: first?.id, event: { type: "subscribed" } });
  const [cards, told] = (await Promise.all(opens)) as [StreamHandle, StreamHandle];
  assert.deepEqual(heard.splice(0), ["frame.told snapshot"]);

  await made.say({ t: "told", on: "state", value: "frozen" });
  assert.deepEqual([cards.state, told.state], ["suspended", "suspended"]);
  assert.deepEqual(await made.said(), [{ t: "unsub", id: first?.id }]);
  // What was on its way is not heard, and time alone opens nothing.
  await made.say({ t: "event", id: first?.id, event: { type: "event", id: null, data: {} } });
  await made.say({ t: "told", value: 1 });
  made.pass(60_000);
  assert.deepEqual([heard, await made.said()], [[], []]);

  await made.say({ t: "told", on: "state", value: "live" });
  const [again] = await made.said();
  assert.notEqual(again?.id, first?.id);
  assert.deepEqual([again?.t, again?.stream, cards.state], ["sub", "cards.changes", "suspended"]);
  await made.say({ t: "event", id: again?.id, event: { type: "subscribed" } });
  assert.deepEqual([heard, cards.state, told.state], [["frame.told resync", "frame.told snapshot", "cards.changes resync"], "live", "live"]);
  made.kernel.close();
});

test("a stream whose socket was lost opens again, and waits longer each time no picture comes", async () => {
  const made = await canvas();
  const { opened, heard, id } = await read(made, "runs.changes", [{ type: "subscribed" }]);
  const handle = await opened;
  let at = id;
  const lost = { class: "uncertain", reason: "answer_lost", message: "Lost.", stage: "surface" };
  for (const wait of [1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000]) {
    await made.say({ t: "result", id: at, refusal: lost });
    assert.equal(handle.state, "unavailable");
    assert.equal(heard.at(-1)?.event, "unavailable");
    made.pass(wait - 1);
    assert.deepEqual(await made.said(), []);
    made.pass(1);
    const [again] = await made.said();
    assert.equal(again?.t, "sub");
    at = again?.id;
  }
  // Its picture came: the next wait is the first again.
  for (const type of ["subscribed", "snapshot"]) await made.say({ t: "event", id: at, event: { type, at: "2026-12-10T09:31:00Z" } });
  assert.equal(handle.state, "live");
  await made.say({ t: "result", id: at, refusal: lost });
  made.pass(1_000);
  const [again] = await made.said();
  // One the home does not answer again is asked for again too.
  made.pass(30_000);
  assert.deepEqual(await made.said(), [{ t: "unsub", id: again?.id }]);
  assert.equal(handle.state, "unavailable");
  handle.close();
  await handle.closed;
  made.pass(60_000);
  assert.deepEqual([handle.state, await made.said()], ["ended", []]);
  made.kernel.close();
});

test("a stream is closed by its page, before or after it opened, and by its home", async () => {
  const made = await canvas();
  const early = made.cyfr.stream("runs.changes", null, () => {});
  early.close();
  await assert.rejects(early, { code: "cancelled" });
  await made.said();
  const { opened, heard, tell } = await read(made, "runs.changes", [{ type: "subscribed" }]);
  const handle = await opened;
  await tell({ type: "ended" });
  await handle.closed;
  assert.deepEqual([handle.state, heard], ["ended", []]);
  for (const wrong of [["", null, () => {}], ["a", 7, () => {}], ["a", null, null]]) await assert.rejects(made.cyfr.stream(...(wrong as [string, null, () => void])), { code: "invalid_argument" });
  assert.deepEqual(await made.said(), []);
  made.kernel.close();
});

test("a page whose port is closed asks for nothing more, and is left waiting for nothing", async () => {
  const made = await canvas();
  const { opened } = await read(made, "runs.changes", [{ type: "subscribed" }]);
  const told = await made.cyfr.stream("frame.told", null, () => {});
  const handle = await opened;
  const pending = made.cyfr.stream("cards.changes", null, () => {});
  const invoked = made.cyfr.invoke("r:local.http:2.0.4", "api#fetch");
  const put = made.cyfr.put("draft", 1, { base: 0 });
  const sent = made.cyfr.card([{ card: "msg_1", act: "dismiss" }]);
  await settle();
  made.kernel.close();
  await assert.rejects(pending, { code: "unavailable" });
  await assert.rejects(invoked, { code: "uncertain" });
  assert.deepEqual([await put, await sent], [{ outcome: "unknown" }, { outcome: "refused", reason: "uncertain" }]);
  await Promise.all([handle.closed, told.closed]);
  assert.deepEqual([handle.state, told.state], ["ended", "ended"]);

  await assert.rejects(made.cyfr.invoke("r:local.http:2.0.4", "api#fetch"), { code: "no_frame" });
  await assert.rejects(made.cyfr.stream("frame.told", null, () => {}), { code: "no_frame" });
  await assert.rejects(made.cyfr.put("draft", 1, { base: 0 }), { code: "no_frame" });
  await assert.rejects(made.cyfr.tell(1), { code: "no_frame" });
  assert.deepEqual(await made.cyfr.card([{ card: "msg_1", act: "dismiss" }]), { outcome: "cancelled" });
  assert.deepEqual(await made.cyfr.open("t:local.a"), { outcome: "cancelled" });
  made.cyfr.ready();
});
