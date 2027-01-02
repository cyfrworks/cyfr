// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The doors of fixture.mjs, against a stand-in for a home that says which of
// them it was asked at: node --test tests/release-boot/fixture-test.mjs
//
// Nobody comes in by another door than the proof named, and a setup link is
// kept until somebody came in by it.

import assert from "node:assert/strict";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import { Cell } from "./fixture.mjs";

const CHALLENGE = Buffer.from('{"challenge":"AAAA","return":"http://localhost/login"}').toString("base64url");
const WORD = "a".repeat(64);

/** A cell whose home refuses for `refuses.reason` whoever signed, while there is one, and what it was asked. */
async function cell(t, refuses) {
  const folder = mkdtempSync(join(tmpdir(), `${process.env.PROOF_RUN_PREFIX ?? ""}cyfr-fixture-test-`));
  const asked = [];
  const home = createServer(async (request, response) => {
    let body = "";
    for await (const piece of request) body += piece;
    const says = (status, value, headers = {}) => response.writeHead(status, { "content-type": "application/json", ...headers }).end(JSON.stringify(value));
    // It stands in for the directory too, which takes every entry.
    if (request.url.startsWith("/directory/")) return says(200, {});
    if (body === "{}" && request.url.startsWith("/auth/")) return says(200, { request: CHALLENGE });
    const { token, code } = JSON.parse(body);
    asked.push([request.url, token ?? code]);
    if (request.url.endsWith("invitation.create")) return says(200, { invited: { code: "a-code" } });
    if (refuses.reason) return says(403, { class: "forbidden", reason: refuses.reason });
    return says(200, {}, { "set-cookie": "cyfr_session=a-cookie; HttpOnly" });
  });
  await new Promise((resolve) => home.listen(0, "127.0.0.1", resolve));
  t.after(() => {
    home.close();
    rmSync(folder, { recursive: true, force: true });
  });
  const { port } = home.address();
  writeFileSync(join(folder, ".env"), `CYFR_PORT=${port}\nCYFR_DIRECTORY_URL=http://127.78.0.2:1\nCYFR_STAND_IN_URL=http://127.0.0.1:${port}\n`);
  writeFileSync(join(folder, "setup"), `http://localhost:${port}/setup#${WORD}\n`);
  return { cell: new Cell(folder, join(folder, "accounts.json")), asked, setup: join(folder, "setup") };
}

test("somebody the home does not let in by their account is not let in by another door", async (t) => {
  for (const reason of ["not_admitted", "not_set_up"]) {
    const { cell: here, asked, setup } = await cell(t, { reason });
    here.keeps({ cookie: "an-administrator" }, "alice", "loopback");
    await assert.rejects(here.signsIn("dave"), ({ rejection }) => rejection.reason === reason);
    assert.deepEqual(asked, [["/auth/sign-in", undefined]]);
    assert.deepEqual(Object.keys(here.people), ["an-administrator"]);
    assert.ok(existsSync(setup));
  }
});

test("a setup link is there until somebody set the home up by it, and then is not", async (t) => {
  const refuses = { reason: "storage_depleted" };
  const { cell: here, asked, setup } = await cell(t, refuses);
  await assert.rejects(here.setsUp("alice"), ({ rejection }) => rejection.reason === "storage_depleted");
  assert.ok(existsSync(setup), "a link nobody came in by is kept");
  refuses.reason = undefined;
  assert.equal((await here.setsUp("alice")).cookie, "a-cookie");
  assert.deepEqual(asked, [["/auth/setup", WORD], ["/auth/setup", WORD]]);
  assert.ok(!existsSync(setup));
  await assert.rejects(here.setsUp("bob"), /no setup link/);
});

test("somebody joins by an invitation of the administrator the proof names", async (t) => {
  const { cell: here, asked } = await cell(t, {});
  here.keeps({ cookie: "an-administrator" }, "alice", "loopback");
  await assert.rejects(here.joins("bob", "a-stranger"), /nobody signed in here/);
  await here.joins("bob", "an-administrator");
  assert.deepEqual(asked, [["/api/v2/call/invitation.create", undefined], ["/auth/invite", "a-code"]]);
});
