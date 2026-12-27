// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { model } from "../../scripts/v2/slice-proof/model.mjs";
import { asked } from "../../scripts/v2/slice-proof/asked.mjs";
import { proof, refused, login, asChannel, confirmed, authority, destination, settle, token, until } from "../teller-proof/home.mjs";
import { channels, pair } from "./bridges.mjs";

const inventory = async (who) => Promise.all(["thread.list", "crew.list"].map((op) => who.call(op, {})));

// Test the transports themselves, including after the owner's session ends.
async function silent(bots, reason) {
  const calls = asked.length;
  const replies = bots.map((bot) => bot.sent.length);
  await Promise.all(bots.map((bot) => bot.blocked(reason)));
  assert.equal(asked.length, calls, reason + ": model called");
  assert.deepEqual(bots.map((bot) => bot.sent.length), replies, reason + ": chat answered");
}

// A fresh prompt is a barrier in the same journal as a guarded model call.
// Cancel it without creating a channel.
async function noCards(who, cards, from) {
  const { card } = await refused(who.call("channel.create", { label: "Journal marker" }), "confirmation_required");
  const before = await cards.before((it) => it.card === card ? true : undefined, { from });
  assert.equal(before.length, 0, "a disabled chat raised a card");
  const marker = cards.items[from].data;
  assert.equal(marker.kind, "fresh_confirmation");
  await settle(who, marker, "cancel");
  await cards.until((it) => it.card === card && it.state === "settled" ? true : undefined, { from });
}

async function resume(who, cards, bots, reason) {
  for (const bot of bots) {
    await who.call("channel.update", { channel: bot.channel, paused: false });
    assert.equal((await channels(who)).find((it) => it.channel === bot.channel).state, "active");
    const from = cards.here;
    const calls = asked.length;
    const at = bot.sent.length;
    const text = "Back after " + reason + " on " + bot.platform;
    await bot.send(text);
    const card = await cards.until((it) => it.line === "credential" && it.state === "open" ? it : undefined, { from });
    await settle(who, card, "allow_once");
    await cards.until((it) => it.card === card.card && it.state === "settled" ? true : undefined, { from });
    await bot.reply(at, new RegExp("You said: " + text));
    assert.equal(asked.length, calls + 1);
  }
  console.log("ok  each platform answers after " + reason);
}

async function exercise(ctx, platform) {
  const { alice, cards } = ctx;
  const begin = asked.length;
  const bot = await pair(ctx, platform);
  const { sent, send, reply, button, update, status } = bot;
  const before = await inventory(alice);
  await send("Group-only message", { group: true });
  for (const command of ["/new", "/threads", "/crew"]) {
    const at = sent.length;
    await send(command);
    await reply(at, /^Open CYFR for that\.$/);
  }
  assert.deepEqual(await inventory(alice), before);
  assert.equal(asked.length, begin);

  // Deliver a real request, then press the platform button on its card.
  async function gate(text, label, duplicate = false) {
    const at = sent.length;
    const from = cards.here;
    const id = await send(text);
    if (duplicate) await send(text, { id });
    const card = await cards.until((it) => it.line === "credential" && it.state === "open" ? it : undefined, { from });
    const { buttons } = await button(at);
    assert.deepEqual([...buttons.keys()].sort(), label === "Deny" ? ["Deny"] : ["Allow once", "Deny"]);
    await send("", { press: buttons.get(label) });
    await reply(at, label === "Deny" ? /^Denied\./ : /^Allowed once\./);
    const answer = await cards.until((it) => it.card === card.card && it.state === "settled" ? it.verdict : undefined, { from });
    assert.equal(answer, label === "Deny" ? "deny" : "allow_once");
    console.log("ok  guarded call", platform, label);
    return at;
  }
  await gate("Do not answer " + platform, "Deny");
  assert.equal(asked.length, begin);
  await update({ allow_once: true });
  const text = "Hello from " + platform;
  const at = await gate(text, "Allow once", true);
  await reply(at, new RegExp("You said: " + text));
  assert.equal(asked.length, begin + 1);

  await gate("Wait silently " + platform, "Allow once");
  await until("model waiting", () => asked.at(-1)?.held);
  const stop = sent.length;
  await send("/stop");
  await reply(stop, /^Stopped\./);
  await until("model stream closed", () => asked.at(-1).hung_up);
  assert.equal(asked.length, begin + 2);
  assert.equal(sent.filter((it) => it.text.includes(text)).length, 1);
  await update({ paused: true });
  assert.equal((await status()).reason, "paused");
  const from = cards.here;
  await silent([bot], "paused");
  await noCards(alice, cards, from);
  console.log("ok  commands, permissions, duplicate, reply, stop and pause", platform);
  return bot;
}

await proof(async (ctx) => {
  const { alice, hosts, cards } = ctx;
  const ceiling = authority.ceilings.find((it) => it.standing === "channel");
  assert.deepEqual(ceiling.operations, ["message.send", "system.settle", "thread.stop"]);
  assert.deepEqual(ceiling.streams, ["system.cards", "thread.events"]);
  const { created } = await confirmed(alice, "channel.create", { label: "Channel API" });
  const client = asChannel(created.token);
  for (const op of ["thread.create", "thread.list", "crew.list"]) {
    await refused(client.call(op, op === "thread.create" ? { title: "Unavailable" } : {}), "forbidden");
  }
  hosts.set("api.openai.com", model);
  await alice.stores({ name: "OpenAI", fields: { value: token() }, destination: destination(["api.openai.com"]) });
  const bots = [];
  for (const platform of ["telegram", "slack", "discord", "whatsapp"]) bots.push(await exercise(ctx, platform));
  await resume(alice, cards, bots, "pause");
  const admin = await login("admin");
  const account = alice.account.identifier;
  const cursor = cards.items.at(-1).seq;
  await admin.call("door.deny", { account });
  await assert.rejects(client.call("message.send", { body: "After removal" }), (e) => e.status === 401);
  await silent(bots, "denied");
  await admin.call("door.allow", { account });
  const back = await login("alice");
  const sync = await back.sync();
  try {
    // Read across the gap left by the revoked session.
    const journal = sync.sub("system.cards", {}, { cursor });
    await noCards(back, journal, 0);
    const listed = await channels(back);
    assert.equal(listed.length, bots.length + 1);
    for (const { reason, state } of listed) assert.deepEqual([state, reason], ["suspended", "person_denied"]);
    await resume(back, journal, bots, "readmission");
    for (const { channel } of listed) {
      await back.call("channel.revoke", { channel });
      await refused(back.call("channel.update", { channel, paused: false }), "conflict", "channel_ended");
    }
    const revoked = await channels(back);
    assert.equal(revoked.length, listed.length);
    assert.ok(revoked.every((it) => it.state === "revoked"));
    const from = journal.here;
    await silent(bots, "revoked");
    await noCards(back, journal, from);
  } finally {
    sync.close();
  }
  console.log("ok  membership denial, readmission and revocation");
});
