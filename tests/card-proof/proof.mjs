// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { setTimeout as sleep } from "node:timers/promises";
import { readLog } from "../browser/account.mjs";
import { referenceOf } from "../browser/device.mjs";
import { channels, pair } from "../chat-proof/bridges.mjs";
import { asChannel, authority, confirmed, destination, home, login, pass, proof, refused, settle, token, until, work } from "../teller-proof/home.mjs";
import { fetchSize, install, sizes, start } from "../teller-proof/registry.mjs";
import { checkFrame } from "./frame.mjs";

const state = work + "/prior.json";
const expected = (name, surface) => authority.settlements
  .filter((it) => it.card === name && it.surface === surface)
  .map((it) => it.verdict).sort();
const question = "DROP TABLE logs";

async function accountHead({ account }) {
  const log = await readLog(new URL(account.directory), account.identifier);
  assert.equal(log.status, 200);
  assert.ok(log.head);
  return log.head;
}

async function before(ctx) {
  const { alice, sync, cards, hosts } = ctx;
  const bob = await login("bob");
  await checkFrame(alice);
  await install(ctx, "probe", "question_probe");
  const value = token();
  let effects = 0;
  hosts.set("recipient.test", (req, res) => {
    assert.ok(req.headers.authorization === "Bearer " + value);
    assert.equal(++effects, 1);
    res.end("yes");
  });
  await alice.stores({ name: "attach", fields: { value }, destination: destination(["recipient.test"], ["GET"]) });
  await alice.stores({ name: "measure", fields: { value: token() }, disclosable: true, destination: destination(["measure.test"]) });
  const { created } = await confirmed(alice, "channel.create", { label: "Other chat" });
  const channel = asChannel(created.token);
  const bot = await pair(ctx, "telegram");
  await bot.update({ allow_once: true });
  await alice.call("channel.update", { channel: created.channel, allow_once: true });

  // Compare what the owner reads and the bridge offers with what a second
  // chat may actually settle, before letting anything continue. All of it is
  // asked for in CYFR: neither chat is told what it is about, nor allows it,
  // though its person lets both allow once what is asked for from them.
  async function check(name, card, at) {
    assert.equal(card.kind, authority.cards.find((it) => it.card === name).kind);
    assert.deepEqual([...card.verdicts].sort(), expected(name, "kernel"));
    const permitted = expected(name, "channel").filter((it) => it !== "allow_once");
    const { text, buttons } = await bot.button(at);
    for (const { value } of card.facts.filter((it) => it.label !== "Asked from")) assert.ok(!text.includes(value), "a chat was told what a card is about");
    assert.ok(!card.payload || !text.includes(card.payload), "a chat was told what a card would do");
    assert.deepEqual([...buttons.keys()].map((word) => word.toLowerCase().replaceAll(" ", "_")).sort(), permitted);
    await refused(settle(bob, card, permitted[0]), "not_found", "card_not_found");
    await refused(settle(alice, { ...card, revision: card.revision + 1 }, permitted[0]), "stale", "card_changed");
    for (const verdict of authority.verdicts) {
      if (!permitted.includes(verdict)) await refused(settle(channel, card, verdict), "forbidden", "verdict_not_allowed_here");
    }
    console.log("ok  owner, revision and channel verdicts", name);
    return buttons;
  }

  let at = bot.sent.length;
  const first = await start(ctx, fetchSize);
  const ordinary = await first.pending();
  assert.equal(ordinary.line, "credential");
  await check("line", ordinary, at);
  assert.equal(effects, 0);
  const results = await Promise.allSettled([alice, sync].map((via) => settle(via, ordinary, "allow_once")));
  const done = results.filter((it) => it.status === "fulfilled");
  assert.equal(done.length, 1);
  assert.equal(done[0].value.settled.revision, ordinary.revision + 1);
  assert.equal(results.find((it) => it.status === "rejected").reason.rejection.reason, "card_settled");
  assert.deepEqual(await first.output(), [{ ok: 3 }]);
  assert.equal(effects, 1);

  for (const [name, line, op] of [["line_secret", "secret", { secret: "value" }], ["line_once", "storage", { delete: "data/stale" }]]) {
    at = bot.sent.length;
    const run = await start(ctx, sizes(op));
    const card = await run.pending();
    assert.equal(card.line, line);
    const buttons = await check(name, card, at);
    if (name === "line_once") {
      await refused(settle(alice, card, "allow_always"), "forbidden", "asked_each_time");
      await settle(channel, card, "deny");
    } else {
      await bot.send("", { press: buttons.get("Deny") });
      await bot.reply(at, /^Denied\./);
    }
    assert.match(JSON.stringify((await run.output())[0].err), /line_denied/);
  }

  at = bot.sent.length;
  const ask = await start(ctx, { entry: "r:proof.question-probe", function: "api#run", input: { statements: [question] } });
  const card = await ask.pending();
  await check("ask", card, at);
  assert.equal(card.payload, question);
  await settle(alice, card, "allow_once");
  assert.deepEqual(await ask.output(), [{ statement: question, answer: "allowed" }]);

  at = bot.sent.length;
  const { card: pending } = await refused(alice.call("channel.create", { label: "Cancelled chat" }), "confirmation_required");
  const fresh = await cards.until((it) => it.card === pending && it.state === "open" ? it : undefined);
  const reference = referenceOf(pending);
  assert.equal((await alice.call("system.card", { reference })).card.card, pending);
  await refused(bob.call("system.card", { reference }), "not_found");
  const buttons = await check("fresh_confirmation", fresh, at);
  await bot.send("", { press: buttons.get("Cancel") });
  await bot.reply(at, /^Cancelled\./);
  await refused(alice.call("system.card", { reference }), "not_found");
  assert.equal((await channels(alice)).length, 2);
  writeFileSync(state, JSON.stringify({ head: await accountHead(alice), cookie: alice.cookie, created, paired: bot.channel }), { mode: 0o600 });
}

async function restored({ alice, hosts, cards }) {
  const { head, cookie, created, paired } = JSON.parse(readFileSync(state));
  const calls = [];
  hosts.set("api.telegram.org", async (req, res) => {
    const method = req.url.split("/").at(-1);
    calls.push(method);
    if (method === "getUpdates") await sleep(250);
    res.writeHead(200, { "content-type": "application/json" }).end('{"ok":true,"result":[]}');
  });
  assert.deepEqual(await accountHead(alice), head);
  const stale = home.session(cookie, alice.account);
  await assert.rejects(stale.call("athanor.get", {}), (e) => e.status === 401);
  const previous = asChannel(created.token);
  await assert.rejects(previous.call("message.send", { body: "stale" }), (e) => e.status === 401);
  const card = await cards.until((it) => it.kind === "restore_checklist" && it.state === "open" ? it : undefined);
  assert.deepEqual(card.verdicts, ["dismiss"]);
  assert.deepEqual(expected(card.kind, "channel"), []);
  const suspended = async () => {
    const all = await channels(alice);
    assert.equal(all.length, 2);
    for (const it of all) assert.deepEqual([it.state, it.reason], ["suspended", "restore"]);
    assert.deepEqual(calls, []);
    return all.find((it) => it.channel === paired);
  };
  const { bot } = await suspended();
  await refused(settle(await login("bob"), card, "dismiss"), "not_found", "card_not_found");
  await settle(alice, card, "dismiss");
  await suspended();
  await confirmed(alice, "system.reenable", { item: bot });
  await suspended();
  await confirmed(alice, "system.reenable", { item: paired });
  await until("Telegram listening again", () => calls.includes("getUpdates"));
  assert.ok(calls.every((it) => it === "getUpdates"));
  const all = await channels(alice);
  assert.equal(all.find((it) => it.channel === paired).state, "active");
  assert.equal(all.find((it) => it.channel === created.channel).state, "suspended");
  // Even with authority restored, a channel has no verdict on a
  // checklist. This is decided before the state of the card is revealed.
  const { created: current } = await confirmed(alice, "channel.create", { label: "After restore" });
  await refused(settle(asChannel(current.token), card, "dismiss"), "forbidden", "verdict_not_allowed_here");
  console.log("ok  declared restore, old sessions and tokens, private checklist, explicit re-enable");
}

await proof(pass === "first" ? before : restored);
