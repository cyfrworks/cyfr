// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { readFileSync, writeFileSync } from "node:fs";
import { open } from "node:fs/promises";
import { text } from "node:stream/consumers";
import { setTimeout as pause } from "node:timers/promises";
import { model } from "../../tests/slice-proof/model.mjs";
import { asked } from "../../tests/slice-proof/asked.mjs";
import { proof, refused, login, asChannel, cell, confirmed, authority, destination, settle, token, until, work } from "../teller-proof/home.mjs";
import { channels, pair } from "./bridges.mjs";

/** The script the README gives for a token of one's own, as it stands there. */
const SCRIPT = readFileSync("README.md", "utf8").split("**A script of yours.**")[1].match(/^```js\n(.*?)^```$/ms)[1];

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
    await reply(at, /^Open CYFR to do that\.$/);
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

// The README's script, run as it says, asks and prints what the Aqua answers.
// The key its turn needs is allowed by its person, whom it told to. Where they
// deny it, and where they end the script's token meanwhile, no answer comes:
// it says so, and ends with a code. Whoever reads it takes the first byte, and
// the rest a while later: an answer longer than a pipe holds comes whole. The
// pipe is a named one, since what Node gives a child of its own holds more.
async function script({ alice, cards }) {
  const [file, pipe] = [work + "/ask.mjs", work + "/ask.out"];
  writeFileSync(file, SCRIPT);
  execFileSync("mkfifo", [pipe]);
  const slowly = async (from) => {
    const { bytesRead, buffer } = await from.read(Buffer.alloc(1), 0, 1, null);
    await pause(1_000);
    const more = await from.readFile();
    await from.close();
    return Buffer.concat([buffer.subarray(0, bytesRead), more]).toString();
  };
  const { created } = await confirmed(alice, "channel.create", { label: "Script" });
  const asks = async (body, answers) => {
    const from = cards.here;
    const calls = asked.length;
    const env = { CYFR: cell.home("loopback").origin, TOKEN: created.token };
    // Each end opens once the other does.
    const [reads, writes] = await Promise.all([open(pipe, "r"), open(pipe, "w")]);
    const ran = spawn(process.execPath, [file, body], { env, stdio: ["ignore", writes.fd, "pipe"], timeout: 90_000 });
    await writes.close();
    const [out, err, ended] = [slowly(reads), text(ran.stderr), once(ran, "close")];
    const card = await cards.until((it) => it.line === "credential" && it.state === "open" ? it : undefined, { from });
    await answers(card);
    const [status] = await ended;
    const [told, ...rest] = (await err).split("\n").slice(0, -1);
    assert.equal(told, `Waits for your answer in CYFR: ${card.title}`);
    return { status, out: await out, rest, calls: asked.length - calls };
  };
  const long = "€".repeat(30_000);
  const answered = await asks(long, (card) => settle(alice, card, "allow_once"));
  assert.deepEqual(answered, { status: 0, out: `You said: ${long}\n`, rest: [], calls: 1 });
  const denied = await asks("Do not answer a script", (card) => settle(alice, card, "deny"));
  assert.deepEqual(denied, { status: 1, out: "", rest: ["No answer: your Aqua's turn failed."], calls: 0 });
  const cut = await asks("Cut a script off", () => alice.call("channel.revoke", { channel: created.channel }));
  assert.deepEqual([cut.status, cut.out, cut.rest.length, cut.calls], [1, "", 1, 0], cut.rest.join("\n"));
  console.log(`ok  the README's script asks by its token and hears the answer, and says why where none comes (${cut.rest[0]})`);
  return created.channel;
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
  await alice.adds();
  const bots = [];
  const scripts = await script(ctx);
  for (const platform of ["telegram", "slack", "discord", "whatsapp"]) bots.push(await exercise(ctx, platform));
  await resume(alice, cards, bots, "pause");
  const admin = await login("admin");
  const account = alice.account.identifier;
  const cursor = cards.items.at(-1).seq;
  await admin.call("door.deny", { account });
  await assert.rejects(client.call("message.send", { body: "After removal" }), (e) => e.status === 401);
  await silent(bots, "denied");
  const { people } = (await admin.call("door.list", { show: "people" })).people;
  const { allowed } = await admin.call("door.allow", { account, seen: people.find((it) => it.account === account).revision });
  assert.equal(allowed.account, account);
  const back = await login("alice");
  const sync = await back.sync();
  try {
    // Read across the gap left by the revoked session.
    const journal = sync.sub("system.cards", {}, { cursor });
    await noCards(back, journal, 0);
    const listed = (await channels(back)).filter(({ channel }) => channel !== scripts);
    assert.equal(listed.length, bots.length + 1);
    for (const { reason, state } of listed) assert.deepEqual([state, reason], ["suspended", "person_denied"]);
    await resume(back, journal, bots, "readmission");
    for (const { channel } of listed) {
      await back.call("channel.revoke", { channel });
      await refused(back.call("channel.update", { channel, paused: false }), "conflict", "channel_ended");
    }
    const revoked = await channels(back);
    assert.equal(revoked.length, listed.length + 1);
    assert.ok(revoked.every((it) => it.state === "revoked"));
    const from = journal.here;
    await silent(bots, "revoked");
    await noCards(back, journal, from);
  } finally {
    sync.close();
  }
  console.log("ok  membership denial, readmission and revocation");
});
