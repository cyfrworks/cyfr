// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The approval proof, run on this machine by run.sh, whose steps
// README.md says:
//
//   node proof.mjs CELL ASKED
//
// ASKED is what the world outside was asked (world.mjs). Whoever signs in
// here does by their account's own key, at the home's door.

import assert from "node:assert/strict";

import { Cell } from "../release-boot/fixture.mjs";
import { MODELS, REAGENT, TOOL, HOST, Runner, facts, keysOf, refusedFor, world } from "./runs.mjs";

const [folder, asked] = process.argv.slice(2);
const step = (what) => console.log(`ok  ${what}`);

const cell = new Cell(folder);
const session = await cell.signsIn("alice");
const [bob, alice] = [await Runner.of(await cell.signsIn("bob")), await Runner.of(session)];
const KEYS = keysOf("work", "home", "own", "elsewhere");
const called = world(asked, KEYS);
const standing = async () => (await session.call("system.answers", {})).answers.answers.map(({ about, caller, line }) => ({ about, caller, line }));

try {
  // credentials
  const stores = async (key, name, more = {}) => (await session.stores({ name, fields: { value: KEYS[key] }, destination: { ...MODELS, paths: [] }, provider: "openai.com", ...more })).entry;
  const work = await stores("work", "OpenAI Work");
  const home = await stores("home", "OpenAI Home");
  await stores("own", "A key of my own", { provider: undefined });
  await stores("elsewhere", "Elsewhere", { destination: { ...MODELS, hosts: ["api.example.com"] } });
  const { entries } = (await session.call("vault.list", {})).entries;
  alice.heard.push(JSON.stringify(entries));
  assert.deepEqual(entries.map(({ name, state, default: first }) => [name, state, first]).toSorted(), ["A key of my own", "Elsewhere", "OpenAI Home", "OpenAI Work"].map((name) => [name, "live", false]));
  step("credentials: a person stores four keys, three of which may be sent where the reagent sends one");

  // asked
  const waits = await alice.begins();
  const { card } = waits;
  assert.deepEqual([card.kind, card.line, card.state, card.title, card.verdicts], ["line", "credential", "open", "Use a credential", ["deny", "allow_once", "allow_always"]]);
  assert.deepEqual([facts(card, "Asked by"), facts(card, "Address")], [[REAGENT], [HOST]]);
  assert.ok(facts(card, "Credential").includes("OpenAI Home"));
  assert.deepEqual(facts(card, "Other credentials that fit (not used)"), ["“OpenAI Work”, “A key of my own”"]);
  assert.deepEqual(called(), [], "a key was sent before its person said so");
  step(`asked: a run that wants a credential waits at a card, which says who asks, for where, which one it would use and which others would fit ("${facts(card, "Other credentials that fit (not used)")}")`);

  // others: a card is its person's to answer
  const never = card.card.replace(/.$/, (last) => (Number.parseInt(last, 16) ^ 1).toString(16));
  assert.notEqual(never, card.card);
  assert.equal(await refusedFor(() => bob.answers(card, "allow_once")), await refusedFor(() => bob.answers({ ...card, card: never }, "allow_once")));
  assert.equal(await refusedFor(() => alice.answers(card, "dismiss")), "verdict_not_allowed_here");
  assert.deepEqual(called(), []);
  step("others: nobody else here answers it, or is told that it is there, and its person answers it by what it offers alone");

  // allow_once
  await alice.answers(card, "allow_once");
  const once = await alice.ends(waits.run);
  assert.equal(once.models?.length, 2, once.why);
  assert.deepEqual([called(), await standing()], [["home"], []]);
  assert.equal(await refusedFor(() => alice.answers(card, "allow_once")), "card_settled");
  step("allow_once: the one it named is sent, once, nothing is kept of the answer, and the card is answered no more");

  // deny
  const denied = await alice.runs("deny");
  assert.equal(denied.card.card === card.card, false);
  assert.equal(denied.why, "The person answered no to this call");
  assert.deepEqual([called(), await standing()], [[], []]);
  step("deny: the next run asks anew, and one its person says no to sends nothing");

  // waits: thirty seconds are all that this reagent has for itself, and its person takes longer
  const reads = { entry: "r:local.http", function: "api#fetch", input: { url: `https://${HOST}/v1/models` } };
  const slow = await alice.begins(reads);
  assert.deepEqual([slow.card.title, facts(slow.card, "Address")], ["Send a request", [HOST]]);
  const open = slow.card.deadline - Date.now();
  assert.ok(open > 280_000 && open <= 300_000, `it is open for ${open} ms`);
  await new Promise((resolve) => setTimeout(resolve, 35_000));
  await alice.answers(slow.card, "allow_once");
  const read = await alice.ends(slow.run);
  assert.equal(read.ok?.status, 200, read.why);
  assert.equal(called().length, 1);
  step("waits: a run whose person takes longer than the thirty seconds it has for itself goes on once they answer");

  // default
  await session.call("vault.update", { entry: work, default: true });
  const other = await alice.runs("allow_always");
  assert.ok(facts(other.card, "Credential").includes("OpenAI Work"));
  assert.deepEqual(facts(other.card, "Other credentials that fit (not used)"), ["“OpenAI Home”, “A key of my own”"]);
  assert.deepEqual(facts(other.card, "Always allow covers"), [`Use “OpenAI Work” at ${HOST}, for GET requests`]);
  assert.deepEqual(called(), ["work"]);
  step("default: the credential its person says is used first is the one the next card names, and the one that is sent");

  // allow_always
  const kept = [{ about: `Use “OpenAI Work” at ${HOST}, for GET requests`, caller: TOOL, line: "credential" }];
  assert.deepEqual(await standing(), kept);
  await alice.runs();
  assert.deepEqual(called(), ["work"]);
  // The answer names a credential. With none marked, another that comes first
  // by its name changes nothing.
  await session.call("vault.update", { entry: work, default: false });
  await alice.runs();
  assert.deepEqual([called(), await standing()], [["work"], kept]);
  step("allow_always: the same reagent uses that one again and asks nobody");

  // first
  await session.call("vault.update", { entry: home, default: true });
  const first = await alice.runs("deny");
  assert.ok(facts(first.card, "Credential").includes("OpenAI Home"));
  assert.deepEqual(facts(first.card, "Other credentials that fit (not used)"), ["“OpenAI Work”, “A key of my own”"]);
  assert.deepEqual([called(), await standing()], [[], kept]);
  await session.call("vault.update", { entry: home, default: false });
  await alice.runs();
  assert.deepEqual([called(), await standing()], [["work"], kept]);
  step("first: one its person says is used first is asked about before the one they always allow, and neither is sent until they say yes");

  // forget
  const { answers } = await session.call("system.answers", {});
  await session.call("system.forget", { answer: answers.answers[0].answer });
  const again = await alice.runs("allow_always");
  assert.ok(facts(again.card, "Credential").includes("OpenAI Home"));
  assert.deepEqual(called(), ["home"]);
  step("forget: an answer its person takes back is asked for again");

  // revoke
  await session.call("vault.revoke", { entry: home });
  assert.deepEqual(await standing(), []);
  const last = await alice.begins();
  assert.deepEqual([facts(last.card, "Credential").includes("OpenAI Work"), facts(last.card, "Other credentials that fit (not used)")], [true, ["“A key of my own”"]]);
  // It ends while the card that names it waits.
  await session.call("vault.revoke", { entry: work });
  assert.equal((await alice.ends(last.run)).why, "No credential you can use fits this request.");
  assert.deepEqual(called(), []);
  step("revoke: a credential that ended takes every answer about it along, and one that ends while its card waits is not sent, nor another in its place");

  alice.keepsSecret(KEYS);
  step("no key is in a card, a list or what a run came to, though the one it was sent to said it");
} finally {
  for (const { sync } of [alice, bob]) sync.close();
}
