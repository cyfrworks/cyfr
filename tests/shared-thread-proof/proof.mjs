// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { model } from "../../tests/slice-proof/model.mjs";
import { endsInTime } from "../lib/home.mjs";
import { proof, refused, login, settle, destination, token, until } from "../teller-proof/home.mjs";

// A Responses API tool call on each aside. The shipped model reagent
// consumes this stream and reports the tool result on its next call.
function script(hosts, key) {
  const seen = [];
  hosts.set("api.openai.com", (req, res, body) => {
    assert.ok(req.headers.authorization === "Bearer " + key);
    const { input, tools } = JSON.parse(body);
    const text = input.findLast((it) => it.role === "user").content[0].text;
    seen.push(text);
    const place = text.includes("Place a note");
    if ((!place && !text.includes("Relay ")) || input.at(-1).type === "function_call_output") return model(req, res, body);
    const name = place ? "put_tiles" : "say_aloud";
    assert.ok(tools.some((it) => it.name === name));
    const args = JSON.stringify(place
      ? { beside: true, tiles: [{ tile_kind: "note", title: "Citrus harvest", text: "Pick the lemons." }] }
      : { body: text.split("Relay ").at(-1) });
    const item = { type: "function_call", name, arguments: args, id: "fc_" + seen.length, call_id: "call_" + seen.length, status: "completed" };
    res.writeHead(200, { "content-type": "text/event-stream" });
    function event(type, data) {
      res.write("event: " + type + "\ndata: " + JSON.stringify({ type, ...data }) + "\n\n");
    }
    event("response.created", { response: { status: "in_progress" } });
    event("response.output_item.added", { output_index: 0, item: { ...item, status: "in_progress", arguments: "" } });
    event("response.function_call_arguments.delta", { item_id: item.id, output_index: 0, delta: args });
    event("response.output_item.done", { output_index: 0, item });
    event("response.completed", { response: { status: "completed", output: [item], usage: { input_tokens: 12, output_tokens: 7 } } });
    res.end();
  });
  return seen;
}

const person = async (who) => (await who.call("athanor.get", {})).athanor.person;
const send = async (who, body, args = {}) => (await who.call("message.send", { body, ...args })).sent;
const event = (stream, body) => stream.until(({ message }) => message?.body === body ? message : undefined);
const see = (stream, state, from = 0) => stream.until(({ turn }) => turn?.state === state ? turn : undefined, { from });
const reads = async (who, about) => (await who.call("memory.recall", { about })).recalled.memories.some((it) => it.text === about);

await proof(async ({ alice, sync, cards, hosts }) => {
  const [bob, cara, admin] = await Promise.all(["bob", "cara", "admin"].map(login));
  const [a, b, c] = await Promise.all([alice, bob, cara].map(person));
  const key = token();
  const seen = script(hosts, key);
  await alice.stores({ name: "OpenAI", fields: { value: key }, destination: destination(["api.openai.com"]) });
  await alice.adds();
  const { created: { thread } } = await alice.call("shared_thread.create", { title: "Citrus" });
  const seat = (who, op, person) => who.call("shared_thread." + op, { thread, person });
  await seat(alice, "add", b);
  const missing = "sth_" + randomUUID().split("-").map((v, i) => i === 2 ? "7" + v.slice(1) : v).join("-");
  for (const who of [admin, cara]) {
    const denied = (id) => refused(who.call("shared_thread.people", { thread: id }), "not_found");
    assert.deepEqual(await denied(thread), await denied(missing));
    assert.ok(!(await who.call("shared_thread.list", {})).threads.threads.some((it) => it.thread === thread));
  }

  const other = await bob.sync();
  try {
    const mine = sync.sub("thread.events", { thread });
    const theirs = other.sub("thread.events", { thread });
    const shared = "pomelo" + randomUUID().replaceAll("-", "");
    await send(bob, shared, { thread });
    await Promise.all([event(mine, shared), event(theirs, shared)]);
    const list = async (who, args) => (await who.call("memory.list", args)).remembered.memories;
    await until("shared memory", async () => (await list(alice, { thread })).some((it) => it.text === shared && it.thread === thread));
    // It is remembered, and found by the Aqua of whoever has theirs listen.
    for (const who of [alice, bob]) {
      assert.equal(await reads(who, shared), false);
      await who.call("shared_thread.update", { thread, aqua_listens: true });
      assert.equal(await reads(who, shared), true);
    }
    assert.equal(seen.length, 0);
    assert.ok(cards.items.every(({ data }) => data.kind === "fresh_confirmation"));
    const sentinel = "orchard" + randomUUID().replaceAll("-", "");
    const { thread: own } = await send(alice, sentinel);
    const daily = sync.sub("thread.events", { thread: own });
    const credential = await cards.until((card) => card.line === "credential" && card.state === "open" ? card : undefined);
    await settle(alice, credential, "allow_always");
    await see(daily, "answered");
    assert.deepEqual(seen, [sentinel]);
    await until("personal recall", () => reads(alice, sentinel));
    for (const who of [admin, bob, cara]) {
      assert.equal(await reads(who, sentinel), false);
      assert.ok(!(await list(who, {})).some((it) => it.text === sentinel));
      await refused(send(who, "other person's thread", { thread: own }), "not_found");
    }

    const aside = async (body) => {
      const from = cards.here;
      const sent = await send(alice, body, { thread, aside: true });
      assert.equal(sent.thread, own);
      return (after = from) => cards.until((it) => it.line === "aloud" && it.state === "open" ? it : undefined, { from: after });
    };
    const joining = await aside("Relay Oranges");
    const narrow = await joining();
    assert.deepEqual(narrow.facts.find((it) => it.label === "Asked by"), { label: "Asked by", value: "“First”, your Aqua", untrusted: false });
    await seat(bob, "add", c);
    const before = cards.here;
    await settle(alice, narrow, "allow_once");
    const wide = await joining(before);
    assert.notEqual(narrow.card, wide.card);
    assert.ok(!theirs.items.some(({ data }) => data.message?.author.aqua));
    await settle(alice, wide, "allow_once");
    assert.equal((await event(theirs, "Oranges")).author.aqua, a);
    console.log("ok  joining requires a fresh decision");

    const leaving = await aside("Relay Lemons");
    const approved = await leaving();
    await seat(bob, "remove", c);
    const at = cards.here;
    await settle(alice, approved, "allow_once");
    await event(theirs, "Lemons");
    assert.ok(!cards.items.slice(at).some(({ data }) => data.line === "aloud" && data.state === "open"));
    await seat(bob, "add", c);

    const placement = await (await aside("Place a note"))();
    const notes = async () => (await bob.call("tile.list", { thread })).tiles.tiles;
    assert.deepEqual(await notes(), []);
    await settle(alice, placement, "allow_once");
    const placed = await theirs.until(({ tile }) => tile);
    assert.equal(placed.author.aqua, a);
    assert.equal(placed.title, "Citrus harvest");
    const published = await notes();
    assert.equal(published.length, 1);
    const [note] = published;
    assert.equal(note.tile, placed.id);
    assert.equal(note.tile_kind, "note");
    assert.equal(note.text, "Pick the lemons.");
    console.log("ok  a shared note appears only after its own aloud decision");

    // The tool report is a personal message derived from the shared thread.
    // Look for its exact id in both views, alongside Alice's own words.
    const report = await daily.until(({ message }) => message?.body.startsWith("say_aloud came to ") ? message : undefined);
    assert.equal(report.author.aqua, a);
    const recall = async () => (await alice.call("memory.recall", { about: "say_aloud " + sentinel, limit: 50 })).recalled.memories;
    const derived = (it) => it.memory === report.id;
    const checkMemory = async (seated) => {
      for (const memories of [await list(alice, {}), await recall()]) {
        assert.ok(memories.some((it) => it.text === sentinel && it.kind === "person"));
        assert.equal(memories.some(derived), seated);
        if (seated) {
          const item = memories.find(derived);
          assert.equal(item.kind, "aqua");
          assert.equal(item.text, report.body);
          assert.ok(item.thread == null);
        }
      }
    };
    const pending = await (await aside("Relay Withheld"))();
    await until("personal memory of the aside", async () => (await recall()).some(derived));
    await checkMemory(true);
    const start = daily.here;
    // She hears the thread to its last item, and once more over a stream that has the one item it was given credit for and waits for more.
    const last = ({ tile }) => tile?.id === placed.id || undefined;
    await mine.until(last);
    const spent = sync.sub("thread.events", { thread }, { cursor: mine.items.at(-2).seq, credit: 1 });
    await spent.until(last);
    const hers = [mine, spent];
    assert.deepEqual(await Promise.all(hers.map(({ ended }) => Promise.race([ended, "open"]))), ["open", "open"]);
    await seat(bob, "remove", a);
    // Said at once, while her streams may be open still: it reaches whoever sits there, and never her.
    const [ended] = await Promise.all([
      endsInTime(Promise.all(hers.map((stream) => stream.ended))),
      send(cara, "Still here", { thread }).then(() => event(theirs, "Still here")),
    ]);
    assert.deepEqual(ended, ["revoked", "revoked"]);
    await see(daily, "stopped", start);
    // The answer comes behind whatever her socket was still to say of a thread.
    assert.equal(await sync.sub("thread.events", { thread }).ended, "refused");
    await refused(settle(alice, pending, "allow_once"), "conflict", "card_settled");
    await refused(send(alice, "unseated", { thread }), "not_found");
    await refused(alice.call("memory.list", { thread }), "not_found");
    assert.equal(await reads(alice, shared), false);
    assert.equal(await reads(bob, shared), true);
    await checkMemory(false);
    assert.ok((await list(bob, { thread })).some((it) => it.text === shared));
    assert.deepEqual(theirs.items.map(({ data }) => data.message?.body ?? data.tile.id), [shared, "Oranges", "Lemons", note.tile, "Still here"]);
    assert.deepEqual(hers.flatMap(({ late }) => late), []);
    assert.ok(!hers.some(({ items }) => items.some(({ data }) => data.message?.body === "Still here")));
    console.log("ok  private turns, a yes that narrows, live seats, shared memory and revocation");
  } finally {
    other.close();
  }
});
