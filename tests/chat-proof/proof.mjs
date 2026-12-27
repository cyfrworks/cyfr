// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { model } from "../../scripts/v2/slice-proof/model.mjs";
import { asked } from "../../scripts/v2/slice-proof/asked.mjs";
import { proof, refused, login, asChannel, confirmed, authority, destination, token, until } from "../teller-proof/home.mjs";
import { channels, pair } from "./bridges.mjs";

const inventory = async (who) => Promise.all(["thread.list", "crew.list"].map((op) => who.call(op, {})));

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
    assert.deepEqual(Object.keys(buttons).sort(), label === "Deny" ? ["Deny"] : ["Allow once", "Deny"]);
    await send("", { press: buttons[label] });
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
  console.log("ok  commands, permissions, duplicate, reply, stop and pause", platform);
  return bot;
}

await proof(async (ctx) => {
  const { alice, hosts } = ctx;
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
  for (const bot of bots) {
    await bot.update({ paused: false });
    assert.equal((await bot.status()).state, "active");
  }
  const admin = await login("admin");
  const account = alice.account.identifier;
  await admin.call("door.deny", { account });
  await assert.rejects(client.call("message.send", { body: "After removal" }), (e) => e.status === 401);
  await admin.call("door.allow", { account });
  const back = await login("alice");
  const listed = await channels(back);
  assert.equal(listed.length, bots.length + 1);
  for (const { channel, reason, state } of listed) {
    assert.deepEqual([state, reason], ["suspended", "person_denied"]);
    await back.call("channel.revoke", { channel });
    await refused(back.call("channel.update", { channel, paused: false }), "conflict", "channel_ended");
  }
  const revoked = await channels(back);
  assert.equal(revoked.length, listed.length);
  assert.ok(revoked.every((it) => it.state === "revoked"));
  console.log("ok  membership denial, readmission and revocation");
});
