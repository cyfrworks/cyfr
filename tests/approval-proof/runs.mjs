// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// What the approval and the share proofs do at a home: a person signed in
// there runs the shipped reagent `r:local.openai`, which asks what models
// a key of theirs reaches, and answers the card that raises. Nothing sleeps and
// looks again: a card and a run's end are heard on the socket they have open.

import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { appendFileSync, readFileSync } from "node:fs";

import { Refused } from "../lib/home.mjs";

export const REAGENT = "r:local.openai:2.1.0";
/** The same, whichever version of it: whom an answer for good is to. */
export const TOOL = "r:local.openai";
export const HOST = "api.openai.com";
/** Where the reagent sends a key, as narrowly as may be said. */
export const MODELS = { hosts: [HOST], scheme: "https", port: 443, methods: ["GET"], paths: ["/v1/models"] };
/** The run that asks what models a key reaches. */
const ASKS = { entry: "r:local.openai", function: "model:chat/chat@1.0.0#models", input: {} };
const ENDED = ["completed", "failed", "stopped", "lapsed", "uncertain"];

/** Which key called, as the world outside says it (world.mjs). */
const by = (key) => createHash("sha256").update(key).digest("hex").slice(0, 16);

/** Why `does` was refused, or a failure when it was not. */
export async function refusedFor(does) {
  try {
    await does();
  } catch (why) {
    if (why instanceof Refused) return why.rejection.reason;
    throw why;
  }
  return assert.fail("nothing refused it");
}

/**
 * A key of each of `names` that nobody else has, which every text of the run is
 * held to not having: what its people are answered here (`Runner.keepsSecret`),
 * and the logs by run.sh, which PROOF_SECRETS tells of them.
 */
export function keysOf(...names) {
  const keys = Object.fromEntries(names.map((name) => [name, `sk-proof-${name}-${randomBytes(16).toString("hex")}`]));
  appendFileSync(process.env.PROOF_SECRETS, Object.values(keys).map((key) => `${key}\n`).join(""));
  return keys;
}

/** What the world outside was asked since `asked` was last looked at, each by the name of the key it was called with. */
export function world(file, keys) {
  let seen = 0;
  const names = new Map(Object.entries(keys).map(([name, key]) => [by(key), name]));
  return () => {
    const lines = readFileSync(file, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
    const since = lines.slice(seen);
    seen = lines.length;
    for (const { method, host, url } of since) assert.deepEqual([method, host, url], ["GET", HOST, "/v1/models"]);
    return since.map((one) => names.get(one.by) ?? `a key nobody here has (${one.by})`);
  };
}

/** Somebody signed in, with the one socket they have open. */
export class Runner {
  /** Every text they were answered, which no key is in. */
  heard = [];

  static async of(session) {
    const runner = new Runner();
    [runner.session, runner.sync] = [session, await session.sync()];
    runner.cards = runner.sync.sub("system.cards");
    return runner;
  }

  /** Begins a run of `call`, and answers it once it waits at a card, `{ run, card }`, or ended without one, `{ run }`. */
  async begins(call = ASKS) {
    const from = this.cards.here;
    const { started } = await this.session.call("run.start", call);
    const events = this.sync.sub("run.events", { run: started.run });
    const stands = await events.until(({ state }) => (state && (state.card || ENDED.includes(state.state)) ? state : undefined));
    const run = { id: started.run, events };
    if (!stands.card) return { run };
    const card = await this.cards.until((it) => (it.card === stands.card ? it : undefined), { from });
    this.heard.push(JSON.stringify(card));
    return { run, card };
  }

  answers(card, verdict) {
    return this.sync.call("system.settle", { card: card.card, revision: card.revision, verdict });
  }

  /** What `run` returned: the `models` it was told of, or whatever else as `ok`, or why there is none, as `why`. */
  async ends({ id, events }) {
    const state = await events.until(({ state }) => (ENDED.includes(state?.state) ? state.state : undefined));
    assert.equal(state, "completed");
    const { output } = (await this.session.call("run.get", { run: id })).run;
    this.heard.push(output);
    const { ok, err } = JSON.parse(output);
    if (err) return { why: err.message };
    return Array.isArray(ok) ? { models: ok.map((model) => model.id) } : { ok };
  }

  /** The whole of one: a run whose card is answered `verdict`, or that is to raise none where that is left out. */
  async runs(verdict) {
    const { run, card } = await this.begins();
    if (verdict) {
      assert.ok(card, "it asked nobody");
      await this.answers(card, verdict);
    } else assert.equal(card, undefined, "it asked again");
    return { card, ...(await this.ends(run)) };
  }

  /** Holds everything they were answered to having none of `keys` in it. */
  keepsSecret(keys) {
    for (const key of Object.values(keys)) for (const text of this.heard) assert.ok(!text.includes(key), "a key is in what its person was answered");
  }
}

/** What a card says under `label`, each time it does. */
export const facts = (card, label) => card.facts.filter((fact) => fact.label === label).map(({ value }) => value);
