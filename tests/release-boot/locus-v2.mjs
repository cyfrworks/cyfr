// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// What locus-v2.sh has beside its home, and what its person does there:
//
//   node locus-v2.mjs world ADDRESS PORT KEY CERTIFICATE     answers https://world.test:PORT/, and
//                                                            prints what it was asked, a line each
//   node locus-v2.mjs runs CELL PORT < COOKIE                the person of that session runs a
//                                                            reagent, which its Locus runs

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createServer } from "node:https";

import { Cell } from "./fixture.mjs";

const HTTP = "r:local.http";
const SAID = "the world outside says hello";

function world([address, port, key, cert]) {
  createServer({ key: readFileSync(key), cert: readFileSync(cert) }, (asked, answer) => {
    console.log(JSON.stringify({ path: asked.url }));
    answer.writeHead(200, { "content-type": "text/plain" }).end(SAID);
  }).listen(Number(port), address);
}

/** How a run ended, once its own stream says so. */
const ENDED = ["completed", "failed", "stopped", "lapsed", "uncertain"];

async function runs([folder, port]) {
  const session = new Cell(folder).session(readFileSync(0, "utf8").trim());
  const sync = await session.sync();
  try {
    const cards = sync.sub("system.cards");
    /** Has the reagent ask for `url`, answers the card that raises with `verdict`, and resolves to how the run ended and what it gave. */
    const fetches = async (url, verdict) => {
      const from = cards.here;
      const { started } = await session.call("run.start", { entry: HTTP, function: "api#fetch", input: { url } });
      const events = sync.sub("run.events", { run: started.run });
      const waits = await events.until(({ state }) => state?.card);
      const card = await cards.until((it) => (it.card === waits ? it : undefined), { from });
      assert.ok(card.verdicts.includes(verdict), `${card.kind} offers ${card.verdicts}`);
      await sync.call("system.settle", { card: card.card, revision: card.revision, verdict });
      const ended = await events.until(({ state }) => (ENDED.includes(state?.state) ? state.state : undefined));
      return { ended, output: (await session.call("run.get", { run: started.run })).run.output ?? "" };
    };
    const let_in = await fetches(`https://world.test:${port}/let-in`, "allow_once");
    assert.equal(let_in.ended, "completed");
    assert.ok(let_in.output.includes(SAID) || let_in.output.includes(Buffer.from(SAID).toString("base64")), "the run was answered by the world outside");
    const denied = await fetches(`https://nowhere.test:${port}/denied`, "deny");
    assert.ok(!denied.output.includes(SAID), "a run its person denied was answered");
    console.log(`ok  a run was let to world.test and ${let_in.ended}; one that was denied ${denied.ended}`);
  } finally {
    sync.close();
  }
}

const [what, ...rest] = process.argv.slice(2);
await { world, runs }[what](rest);
