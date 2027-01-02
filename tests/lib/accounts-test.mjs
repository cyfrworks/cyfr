// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// tests/lib/accounts.mjs, against the directory's stand-in where it writes to
// one: node --test tests/lib/accounts-test.mjs
//
// That a home believes such a log is crates/cyfr-fixture's to show, whose tests
// put people in one by the accounts beside them, made here.

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { createServer } from "node:http";
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { accountsIn, accountsOf, published } from "./accounts.mjs";

const DIRECTORY = "https://dir.test";
const STAND_IN = fileURLToPath(new URL("../registry-stand-in/standin.py", import.meta.url));

function place(t) {
  const folder = mkdtempSync(join(tmpdir(), `${process.env.PROOF_RUN_PREFIX ?? ""}cyfr-accounts-test-`));
  t.after(() => rmSync(folder, { recursive: true, force: true }));
  return folder;
}

test("an account is kept with its keys, and is who it was wherever it is asked for", (t) => {
  const file = join(place(t), "accounts.json");
  assert.deepEqual(accountsIn(file), {});
  const [first] = accountsOf(file, DIRECTORY, ["alice"]);
  assert.equal(statSync(file).mode & 0o777, 0o600);
  const [again, bob] = accountsOf(file, DIRECTORY, ["alice", "bob"]);
  assert.deepEqual(again, first);
  assert.notEqual(bob.identifier, first.identifier);
  assert.throws(() => accountsOf(file, "https://other.test", []), /are at https:\/\/dir\.test/);
  assert.throws(() => accountsOf(file, DIRECTORY, ["Not A Name"]), /no name of an account/);
  assert.deepEqual(Object.keys(accountsIn(file)), ["alice", "bob"]);
});

test("its directory holds its log, entry by entry, and nowhere but on this machine", async (t) => {
  const folder = place(t);
  const [ready, state] = [join(folder, "ready"), join(folder, "state.json")];
  const served = spawn("python3", ["-I", STAND_IN, "--address", "127.0.0.1", "--port", "0", "--directory", DIRECTORY, "--state", state, "--ready-file", ready], { stdio: "ignore" });
  t.after(async () => {
    served.kill();
    await once(served, "exit");
  });
  for (const until = Date.now() + 20_000; !existsSync(ready); ) {
    assert.ok(Date.now() < until, "the stand-in does not serve");
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  const url = `http://127.0.0.1:${readFileSync(ready, "utf8").trim()}`;
  const [alice] = accountsOf(join(folder, "accounts.json"), DIRECTORY, ["alice"]);
  // Twice: one that is there already is answered as it was.
  for (let time = 0; time < 2; time++) await published(url, alice);
  assert.deepEqual(alice.log.map((entry) => JSON.parse(entry).kind), ["genesis", "add_key"]);
  assert.match(alice.device.kid, /^sha256:[0-9a-f]{64}$/, "their computer is beside the account, and not on it");
  assert.deepEqual(JSON.parse(readFileSync(state, "utf8")).logs[alice.identifier].entries, alice.log);
  for (const elsewhere of ["https://cyfr.run", "http://192.0.2.1:80", "http://localhost:1"]) {
    await assert.rejects(published(elsewhere, alice), /not on this machine/);
  }
});

test("a stand-in that sends it on to somebody else is refused, and nobody else is written to", async (t) => {
  const asked = [];
  const serves = async (answers) => {
    const server = createServer((request, response) => {
      request.resume();
      answers(request, response);
    });
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    t.after(() => {
      server.close();
      server.closeAllConnections();
    });
    return `http://127.0.0.1:${server.address().port}`;
  };
  const elsewhere = await serves(({ url }, response) => {
    asked.push(url);
    response.end("{}");
  });
  const sends = await serves(({ url }, response) => response.writeHead(307, { location: `${elsewhere}${url}` }).end());
  const [alice] = accountsOf(join(place(t), "accounts.json"), DIRECTORY, ["alice"]);
  await assert.rejects(published(sends, alice));
  assert.deepEqual(asked, []);
  // The control: the other one takes what it is asked itself.
  await published(elsewhere, alice);
  assert.equal(asked.length, alice.log.length);
});
