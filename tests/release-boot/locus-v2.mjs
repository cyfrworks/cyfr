// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// What locus-v2.sh has beside its home, and what its person does there:
//
//   node locus-v2.mjs world ADDRESS PORT KEY CERTIFICATE READY
//       answers at https://ADDRESS:PORT/ under each name the certificate has,
//       and prints what it was asked, a line each. READY is there once it does.
//   node locus-v2.mjs runs CELL PORT < COOKIE
//       the person of that session runs a reagent, which its Locus runs

import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:https";

import { Cell } from "./fixture.mjs";

const HTTP = "r:local.http";
const SAID = "the world outside says hello";

function world([address, port, key, cert, ready]) {
  createServer({ key: readFileSync(key), cert: readFileSync(cert) }, (asked, answer) => {
    console.log(JSON.stringify({ path: asked.url }));
    answer.writeHead(200, { "content-type": "text/plain" }).end(SAID);
  }).listen(Number(port), address, () => writeFileSync(ready, ""));
}

/** How a run ended, once its own stream says so. */
const ENDED = ["completed", "failed", "stopped", "lapsed", "uncertain"];

async function runs([folder, port]) {
  const session = new Cell(folder).session(readFileSync(0, "utf8").trim());
  const sync = await session.sync();
  try {
    const cards = sync.sub("system.cards");
    /** Has the reagent ask for `url`, answers the card that raises with `verdict`, and resolves to what the function returned: every one of these runs completes, and says what came of its call. */
    const fetches = async (url, verdict) => {
      const from = cards.here;
      const { started } = await session.call("run.start", { entry: HTTP, function: "api#fetch", input: { url } });
      const events = sync.sub("run.events", { run: started.run });
      const waits = await events.until(({ state }) => state?.card);
      const card = await cards.until((it) => (it.card === waits ? it : undefined), { from });
      assert.ok(card.verdicts.includes(verdict), `${card.kind} offers ${card.verdicts}`);
      await sync.call("system.settle", { card: card.card, revision: card.revision, verdict });
      const ended = await events.until(({ state }) => (ENDED.includes(state?.state) ? state.state : undefined));
      assert.equal(ended, "completed");
      return JSON.parse((await session.call("run.get", { run: started.run })).run.output);
    };
    const { ok } = await fetches(`https://world.test:${port}/let-in`, "allow_once");
    assert.deepEqual([ok?.status, Buffer.from(ok?.body ?? "", "base64").toString()], [200, SAID]);
    const denied = await fetches(`https://nowhere.test:${port}/denied`, "deny");
    assert.deepEqual(Object.keys(denied), ["err"]);
    assert.match(denied.err.refused ?? "", /\(line_denied\)$/);
    console.log("ok  a run its person let to world.test is answered there, and one they denied nowhere.test is told line_denied");
  } finally {
    sync.close();
  }
}

const [what, ...rest] = process.argv.slice(2);
switch (what) {
  case "world":
    world(rest);
    break;
  case "runs":
    await runs(rest);
    break;
  default:
    console.error("usage: locus-v2.mjs world ADDRESS PORT KEY CERTIFICATE READY | runs CELL PORT");
    process.exit(64);
}
