// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import { inventory, written } from "../../crates/teller/tests/custody-proof/scan.mjs";
import { clean, files } from "./closed.mjs";
import { proof, work, server, teller, pass, token, destination, settle, until } from "./home.mjs";
import { install, start, sizes, fetchSize } from "./registry.mjs";

const docker = (...args) => execFileSync("docker", args, { encoding: "utf8" });
const inspect = (name) => JSON.parse(docker("inspect", name))[0];
const uid = (name) => docker("exec", name, "cat", "/proc/1/status").match(/^Uid:\s+(.*)$/m)[1].split(/\s+/).map(Number);
const first = pass === "first";
const path = work + "/canaries";
if (first) writeFileSync(path, JSON.stringify({ attach: token() + "+/=", show: token() + "%&" }), { mode: 0o600 });
const keys = JSON.parse(readFileSync(path));
const wanted = inventory(keys);

// Only the disposable cell's own daemon. The scanner receives synthetic
// needles on stdin. The absolute description path is a positive control.
function checkMemory() {
  const target = inspect(server);
  const control = work + "/cell/home.json";
  assert.ok(target.Args.includes(control) && target.Args.some((arg) => arg.endsWith("/bin/cyfrd")));
  const scan = process.cwd() + "/crates/teller/tests/custody-proof/scan.mjs";
  docker("pause", target.Id);
  try {
    const result = JSON.parse(execFileSync("docker", ["run", "--rm", "-i", "--network", "none",
      "--pid", "container:" + target.Id, "--cap-drop", "ALL", "--cap-add", "SYS_PTRACE",
      "--read-only", "-v", scan + ":/scan.mjs:ro", "node:22-slim", "node", "/scan.mjs", "1"],
      { input: written({ ...wanted, control: Buffer.from(control) }) }));
    assert.ok(result.whole && result.read > 0 && result.read + result.guarded === result.mapped);
    assert.deepEqual(result.found, ["control"]);
    console.log("ok  searched all readable mappings", result.read, "bytes");
  } finally {
    docker("unpause", target.Id);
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
    await alice.stores({ name: "attach", provider: "measure", fields: { value: keys.attach }, destination: destination(["recipient.test"], ["GET"]) });
    // The manifest asks for this provider's actual value. No entry
    // qualifies until the owner explicitly makes one disclosable.
    const unavailable = await start(ctx, sizes({ secret: "value" }));
    assert.match(JSON.stringify((await unavailable.output())[0].err), /setup_required/);
    await alice.stores({ name: "measure", fields: { value: keys.show }, disclosable: true, destination: destination(["measure.test"]) });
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
  checkMemory();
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
  for (const stream of [cards, ...watches]) clean(Buffer.from(JSON.stringify(stream.items)), wanted, stream.name);
  assert.equal(count, 1);
  checkMemory();
  files(work + "/cell/home", wanted);
});
