// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { inventory, written } from "../../crates/teller/tests/custody-proof/scan.mjs";
import { Refused } from "../lib/home.mjs";
import { clean, files } from "./closed.mjs";
import { proof, work, server, teller, pass, token, destination, settle, until } from "./home.mjs";
import { install, start, sizes, fetchSize, reads } from "./registry.mjs";

const pinned = execFileSync("scripts/lib/image-pin.sh", ["Dockerfile", "node"], { encoding: "utf8" }).trim();
const docker = (...args) => execFileSync("docker", args, { encoding: "utf8" });
const inspect = (name) => JSON.parse(docker("inspect", name))[0];
const uid = (name) => docker("exec", name, "cat", "/proc/1/status").match(/^Uid:\s+(.*)$/m)[1].split(/\s+/).map(Number);
const first = pass === "first";
const path = work + "/canaries";
// A row of the home's that is no secret, and is looked for where the home
// keeps its rows: the name the first credential is stored under.
const row = work + "/planted";
if (first) {
  writeFileSync(path, JSON.stringify({ attach: token() + "+/=", show: token() + "%&" }), { mode: 0o600 });
  writeFileSync(row, "row-" + randomBytes(16).toString("hex"));
}
const keys = JSON.parse(readFileSync(path));
const planted = readFileSync(row, "utf8");
const wanted = inventory(keys);
// How long a run goes on once its read of a secret was answered, for the home
// to be looked through meanwhile: several times what that takes.
const READ_STAYS_OPEN_MS = 15000;

// Only the disposable cell's own daemon. The scanner receives synthetic
// needles on stdin. The absolute description path is a positive control, and
// so is each of `open`: bytes that are no secret and that the home holds for
// as long as the step it is looked through at is open.
function checkMemory(when, open = {}) {
  const target = inspect(server);
  const control = work + "/cell/home.json";
  assert.ok(target.Args.includes(control) && target.Args.some((arg) => arg.endsWith("/bin/cyfrd")));
  const scan = process.cwd() + "/crates/teller/tests/custody-proof/scan.mjs";
  const controls = { control: Buffer.from(control), ...open };
  docker("pause", target.Id);
  try {
    const result = JSON.parse(execFileSync("docker", ["run", "--rm", "-i", "--network", "none",
      "--pid", "container:" + target.Id, "--cap-drop", "ALL", "--cap-add", "SYS_PTRACE",
      "--read-only", "-v", scan + ":/scan.mjs:ro", pinned, "node", "/scan.mjs", "1"],
      { input: written({ ...wanted, ...controls }) }));
    assert.ok(result.whole && result.read > 0 && result.read + result.guarded === result.mapped);
    assert.deepEqual(result.found, Object.keys(controls).sort());
    console.log("ok  searched all readable mappings", result.read, "bytes", when);
  } finally {
    docker("unpause", target.Id);
  }
}

// Stores a credential, and looks through the home while its `vault.put` is
// open. The teller is stopped meanwhile, for far less long than the home waits
// for it: the home has asked it to open what was sealed and has no answer. The
// same call is made twice under one key. The home does one of them and says of
// the other that it is still being done, which is how the first is known to
// be open.
async function storesHeld(alice, entry) {
  const call = alice.call.bind(alice);
  alice.call = async (op, args, said = {}) => {
    if (op !== "vault.put" || !said.confirmation) return call(op, args, said);
    let open;
    docker("pause", teller);
    try {
      const asked = [0, 1].map((at) => call(op, args, said).then((answer) => ({ at, answer }), (why) => ({ at, why })));
      const { at, why } = await Promise.race(asked);
      assert.ok(why instanceof Refused, "a vault.put was answered by a teller that is stopped");
      assert.equal(why.rejection.reason, "call_in_progress", why.message);
      open = asked[1 - at];
      checkMemory("with a sealed vault.put open", { "the sealed message": Buffer.from(args.sealed.ciphertext) });
    } finally {
      docker("unpause", teller);
    }
    const { answer, why } = await open;
    if (why) throw why;
    return answer;
  };
  try {
    return await alice.stores(entry);
  } finally {
    delete alice.call;
  }
}

await proof(async (ctx) => {
  const { alice, hosts, cards } = ctx;
  const watches = [];
  const sub = ctx.sync.sub.bind(ctx.sync);
  ctx.sync.sub = (...args) => {
    const stream = sub(...args);
    watches.push(stream);
    return stream;
  };
  const users = [uid(server), uid(teller)];
  for (const ids of users) assert.ok(ids[0] > 0 && ids.every((id) => id === ids[0]));
  assert.notEqual(users[0][0], users[1][0]);
  for (const [role, own, other] of [[server, "home", "teller"], [teller, "teller", "home"]]) {
    const mounts = inspect(role).Mounts.map(({ Source }) => Source);
    assert.ok(mounts.includes(work + "/cell/" + own));
    assert.ok(!mounts.some((path) => (work + "/cell/" + other + "/").startsWith(path + "/")));
  }
  const send = alice.home.send.bind(alice.home);
  alice.home.send = async (...args) => {
    const answer = await send(...args);
    clean(answer.body, wanted, "public response");
    clean(Buffer.from(JSON.stringify(answer.headers)), wanted, "response headers");
    return answer;
  };
  if (first) {
    await install(ctx, "probe");
    await storesHeld(alice, { name: planted, provider: "measure", fields: { value: keys.attach }, destination: destination(["recipient.test"], ["GET"]) });
    // The manifest asks for this provider's actual value. No entry
    // qualifies until the owner explicitly makes one disclosable.
    const unavailable = await start(ctx, sizes({ secret: "value" }));
    assert.match(JSON.stringify((await unavailable.output())[0].err), /setup_required/);
    await storesHeld(alice, { name: "measure", fields: { value: keys.show }, disclosable: true, destination: destination(["measure.test"]) });
  }
  let held;
  let count = 0;
  hosts.set("recipient.test", (request, response) => {
    assert.ok(request.headers.authorization === "Bearer " + keys.attach);
    assert.equal(request.url, "/read");
    assert.equal(++count, 1);
    held = response;
  });
  const request = await start(ctx, fetchSize);
  const asked = await request.pending();
  assert.equal(asked.line, "credential");
  assert.equal(count, 0);
  await settle(alice, asked, "allow_once");
  await until("the authorized request", () => held);
  checkMemory("with an attached request open");
  held.end("yes");
  assert.deepEqual(await request.output(), [{ ok: 3 }]);
  const attached = await start(ctx, sizes({ secret: "attached" }));
  assert.match(JSON.stringify((await attached.output())[0].err), /disclosure_refused/);
  for (const verdict of ["deny", "allow_once"]) {
    const show = await start(ctx, sizes({ secret: "value" }));
    const card = await show.pending();
    assert.equal(card.line, "secret");
    await settle(alice, card, verdict);
    const [result] = await show.output();
    if (verdict === "deny") assert.match(JSON.stringify(result.err), /line_denied/);
    else assert.deepEqual(result, { ok: keys.show.length });
  }
  assert.equal(count, 1);
  checkMemory("with every run so far over");
  // A read that stays open: the run reads the value, says once that was
  // answered, and goes on. The home is looked through then, and says after
  // it that the run is still going: it was open all the while.
  const reading = await start(ctx, reads(READ_STAYS_OPEN_MS));
  const shows = await reading.pending();
  assert.equal(shows.line, "secret");
  await settle(alice, shows, "allow_once");
  await reading.said((said) => said.read);
  checkMemory("with a disclosed read open");
  assert.equal(await reading.stands(), "running", "the read was over before the home had been looked through");
  // What it answers in the end is the value itself, and has the mask where
  // that would be. On its way to the mask it passes the home, so the home's
  // memory is looked through before this and not after it.
  const read = Buffer.from(JSON.stringify(await reading.output()));
  assert.ok(read.includes("[REDACTED]"), "the run was shown no value");
  clean(read, wanted, "what the run answered");
  for (const stream of [cards, ...watches]) clean(Buffer.from(JSON.stringify(stream.items)), wanted, stream.name);
  files(work + "/cell/home", wanted, { "home.db": "./home.db\0", "home.db-wal": "./home.db-wal\0", "planted row": planted });
});
