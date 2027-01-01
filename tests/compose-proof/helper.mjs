// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// What a person does in tests/compose-proof/run.sh's cases, on a running cyfrd,
// through tests/lib/accounts.mjs and tests/lib/home.mjs:
//
//   node tests/compose-proof/helper.mjs COMMAND < its settings, one JSON object

import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";

import { accountsIn, accountsOf, published } from "../lib/accounts.mjs";
import { Home, Refused } from "../lib/home.mjs";

const ENDED = ["completed", "failed", "stopped", "lapsed", "uncertain"];

function makeHome(cfg) {
  const authority = cfg.ca_file ? readFileSync(cfg.ca_file, "utf8") : undefined;
  return new Home({
    origin: cfg.origin,
    port: cfg.port ? Number(cfg.port) : undefined,
    at: cfg.at,
    authority,
    headers: cfg.headers ?? {},
    within: cfg.within ?? 30_000,
  });
}

async function cmdSetup(cfg) {
  const [account] = accountsOf(cfg.accounts_file, cfg.directory, [cfg.name]);
  await published(cfg.stand_in, account);
  const home = makeHome(cfg);
  const session = await home.setUp(account, cfg.token);
  const { athanor } = await session.call("athanor.get", {});
  console.log(JSON.stringify({
    identifier: account.identifier,
    person: athanor.person,
    athanor: athanor.athanor,
    cookie: session.cookie,
    cookie_name: home.cookieName,
  }));
}

async function cmdSignIn(cfg) {
  const account = accountsIn(cfg.accounts_file)[cfg.name];
  if (!account) throw new Error(`unknown account ${cfg.name}`);
  const home = makeHome(cfg);
  const session = await home.signIn(account);
  const { athanor } = await session.call("athanor.get", {});
  console.log(JSON.stringify({
    person: athanor.person,
    athanor: athanor.athanor,
    cookie: session.cookie,
    cookie_name: home.cookieName,
  }));
}

/** What a browser that has `cookie` of that origin is answered: who it is there, or nothing where it lets nobody in. */
async function cmdLetsIn(cfg) {
  const home = makeHome(cfg);
  const { status, body } = await home.send("POST", "/api/v2/call/athanor.get", {
    headers: { "content-type": "application/json", ...home.session(cfg.cookie).headers },
    body: "{}",
  });
  const said = JSON.parse(body.toString());
  assert.ok(status === 200 || (status === 401 && said.class === "unauthenticated"), `athanor.get answered ${status} ${said.reason}`);
  console.log(JSON.stringify({ athanor: said.athanor?.athanor ?? "" }));
}

/** Where the person of a session is signed in, as it lists it: each address once. */
async function cmdSignedInAt(cfg) {
  const session = await openSession(cfg);
  const { listed } = await session.call("session.list", {});
  console.log(JSON.stringify({ addresses: [...new Set(listed.sessions.map(({ address }) => address))].sort().join(" ") }));
}

async function openSession(cfg) {
  const account = accountsIn(cfg.accounts_file)[cfg.name];
  if (!account) throw new Error(`unknown account ${cfg.name}`);
  const home = makeHome(cfg);
  return cfg.cookie ? home.session(cfg.cookie, account) : await home.signIn(account);
}

async function cmdNoteAdd(cfg) {
  const session = await openSession(cfg);
  const { added } = await session.call("note.add", { body: cfg.body });
  console.log(JSON.stringify({ note: added.note }));
}

async function cmdNoteList(cfg) {
  const session = await openSession(cfg);
  const { notes } = await session.call("note.list", {});
  console.log(JSON.stringify({ bodies: notes.notes.map((n) => n.body) }));
}

async function cmdCheckOriginWs(cfg) {
  const session = await openSession(cfg);
  const home = session.home;
  const good = await home.send("POST", "/api/v2/call/athanor.get", {
    body: "{}",
    origin: home.origin,
    headers: { "content-type": "application/json", ...session.headers },
  });
  assert.equal(good.status, 200, `own-origin call answered ${good.status}: ${good.body}`);
  const bad = await home.send("POST", "/api/v2/call/athanor.get", {
    body: "{}",
    origin: "https://evil.example",
    headers: { "content-type": "application/json", ...session.headers },
  });
  assert.equal(bad.status, 403, `foreign-origin call answered ${bad.status}: ${bad.body}`);

  const sync = await session.sync();
  sync.close();

  let rejected = 0;
  try {
    const evilHome = new Home({
      origin: home.origin,
      at: cfg.at,
      authority: cfg.ca_file ? readFileSync(cfg.ca_file, "utf8") : undefined,
      headers: cfg.headers ?? {},
    });
    await evilHome.upgrade("/sync", { headers: { ...session.headers, origin: "https://evil.example" } });
  } catch (err) {
    const m = /answered (\d+)/.exec(err.message);
    rejected = m ? Number(m[1]) : -1;
  }
  assert.equal(rejected, 403, `/sync with foreign origin answered ${rejected}, not 403`);
  console.log(JSON.stringify({ ok: true }));
}

async function cmdShutdownCreate(cfg) {
  const session = await openSession(cfg);
  await session.confirmed("toolserver.create", {
    server: cfg.server,
    at: { url: { url: cfg.url } },
  });
  const deadline = Date.now() + 20_000;
  let tools = [];
  let last = null;
  while (Date.now() < deadline) {
    last = await session.call("toolserver.list", { server: cfg.server });
    tools = last.tools?.tools?.map((t) => t.tool) ?? [];
    if (tools.includes("hold")) break;
    await new Promise((r) => setTimeout(r, 200));
  }
  if (!tools.includes("hold")) {
    const servers = await session.call("toolserver.list", {});
    assert.deepEqual(tools, ["hold"], `expected ["hold"], got ${JSON.stringify(last)} (servers: ${JSON.stringify(servers)})`);
  }
  console.log(JSON.stringify({ tools }));
}

async function cmdShutdownHold(cfg) {
  const session = await openSession({ ...cfg, within: 90_000 });
  const sync = await session.sync();
  const cards = sync.sub("system.cards");
  await new Promise((r) => setTimeout(r, 150));
  writeFileSync(cfg.ready_file, "ready\n");

  let streamOk = false;
  const streamDone = sync.over.then((end) => {
    streamOk = true;
    writeFileSync(cfg.stream_end, `0 ${(Date.now() / 1000).toFixed(3)} ${JSON.stringify(end)}\n`);
  });

  let callOk = false;
  const callDone = session
    .call("toolserver.call", { server: cfg.server, tool: "hold", arguments: {} })
    .then(
      (ok) => {
        callOk = true;
        writeFileSync(cfg.task_end, `0 ${(Date.now() / 1000).toFixed(3)} ${JSON.stringify(ok)}\n`);
      },
      (err) => {
        const msg = err instanceof Refused ? `${err.status} ${err.rejection?.reason}` : String(err?.message || err);
        const timedOut = !(err instanceof Refused) && /timed out|aborted|no answer within|\bwithin\s+\d+\s*ms\b/i.test(msg);
        callOk = !timedOut;
        writeFileSync(cfg.task_end, `${timedOut ? 2 : 1} ${(Date.now() / 1000).toFixed(3)} ${msg}\n`);
      },
    );

  void cards;
  await Promise.all([streamDone, callDone]);
  if (!streamOk || !callOk) {
    throw new Error(`shutdown-hold did not close cleanly (streamOk=${streamOk}, callOk=${callOk})`);
  }
}

async function cmdRuntimeFiles(cfg) {
  const session = await openSession(cfg);
  const seedDeadline = Date.now() + 30_000;
  for (;;) {
    try {
      const { entry } = await session.call("entry.inspect", { entry: "r:local.files" });
      if (entry?.active) break;
    } catch (err) {
      if (!(err instanceof Refused) || err.status !== 404) throw err;
    }
    if (Date.now() >= seedDeadline) {
      throw new Error("r:local.files was not seeded within 30 s");
    }
    await new Promise((r) => setTimeout(r, 200));
  }
  const sync = await session.sync();
  try {
    const cards = sync.sub("system.cards");
    // How often its person was asked in the last run.
    let asked = 0;
    const runFn = async (fn, input) => {
      const from = cards.here;
      const { started } = await session.call("run.start", {
        entry: "r:local.files",
        function: `api#${fn}`,
        input,
      });
      const events = sync.sub("run.events", { run: started.run });
      let seen = 0;
      const settled = new Set();
      for (;;) {
        const state = await events.until((ev) => {
          if (ev.state?.card && !settled.has(ev.state.card)) return { card: ev.state.card };
          if (ENDED.includes(ev.state?.state)) return { ended: ev.state.state };
          return undefined;
        }, { from: seen });
        seen = events.here;
        if (state.card) {
          settled.add(state.card);
          const card = await cards.until((c) => (c.card === state.card ? c : undefined), { from });
          await sync.call("system.settle", { card: card.card, revision: card.revision, verdict: "allow_once" });
          continue;
        }
        assert.equal(state.ended, "completed", `r:local.files api#${fn} ended ${state.ended}`);
        asked = settled.size;
        break;
      }
      const { run } = await session.call("run.get", { run: started.run });
      const parsed = typeof run.output === "string" ? JSON.parse(run.output) : run.output;
      assert.ok(parsed && "ok" in parsed, `unexpected output: ${JSON.stringify(parsed)}`);
      return parsed.ok;
    };

    const written = await runFn("write-text", { path: "data/compose-proof.txt", content: cfg.mark });
    assert.equal(written.bytes, Buffer.byteLength(cfg.mark), `bytes mismatch: ${JSON.stringify(written)}`);
    const readBack = await runFn("read-text", { path: "data/compose-proof.txt" });
    assert.equal(readBack.content, cfg.mark, `content mismatch: ${JSON.stringify(readBack)}`);
    const replaced = await runFn("replace", { path: "data/compose-proof.txt", find: cfg.mark, content: "Done by Friday" });
    assert.equal(replaced, 1, `places mismatch: ${JSON.stringify(replaced)}`);
    // For the one read, and for the write that is held to what it read.
    assert.equal(asked, 2, `api#replace asked ${asked} times`);
    const found = await runFn("grep", { pattern: "^done by \\w+day$", regex: true, include: "compose-proof.txt" });
    assert.deepEqual(found.matches, [{ file: "data/compose-proof.txt", line: 1, content: "Done by Friday", context: [] }]);
    console.log(JSON.stringify({ bytes: written.bytes, content: readBack.content }));
  } finally {
    sync.close();
  }
}

const [cmd] = process.argv.slice(2);
const cfg = JSON.parse(readFileSync(0, "utf8"));
try {
  switch (cmd) {
    case "setup":
      await cmdSetup(cfg);
      break;
    case "sign-in":
      await cmdSignIn(cfg);
      break;
    case "lets-in":
      await cmdLetsIn(cfg);
      break;
    case "signed-in-at":
      await cmdSignedInAt(cfg);
      break;
    case "note-add":
      await cmdNoteAdd(cfg);
      break;
    case "note-list":
      await cmdNoteList(cfg);
      break;
    case "check-origin-ws":
      await cmdCheckOriginWs(cfg);
      break;
    case "shutdown-create":
      await cmdShutdownCreate(cfg);
      break;
    case "shutdown-hold":
      await cmdShutdownHold(cfg);
      break;
    case "runtime-files":
      await cmdRuntimeFiles(cfg);
      break;
    default:
      throw new Error(`unknown command: ${cmd}`);
  }
} catch (err) {
  console.error(err?.stack || String(err));
  process.exit(1);
}
