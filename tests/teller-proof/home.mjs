// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The release, signed in through its public door. All four drivers use
// the same TLS relay, and each registers only the hosts it expects.
import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { appendFileSync, readFileSync } from "node:fs";
import { createServer } from "node:https";
import { once } from "node:events";
import { setTimeout as sleep } from "node:timers/promises";
import { Cell } from "../release-boot/fixture.mjs";
import { Refused } from "../lib/home.mjs";

export const [, , work, socket, pass, server, teller] = process.argv;
export const cell = new Cell(work + "/cell");
export const home = cell.home();
home.within = 45000;
export const login = (name) => home.signIn(cell.account(name));
export const authority = JSON.parse(readFileSync("contracts/authority.json"));
export function token() {
  const value = randomBytes(32).toString("base64url");
  appendFileSync(work + "/redactions", value + "\n", { mode: 0o600 });
  return value;
}

export async function until(what, look) {
  const end = Date.now() + 45000;
  do {
    const answer = await look();
    if (answer) return answer;
    await sleep(80);
  } while (Date.now() < end);
  throw new Error("Timed out awaiting " + what);
}

export async function refused(task, kind, reason) {
  try {
    await task;
  } catch (error) {
    if (!(error instanceof Refused)) throw error;
    assert.equal(error.rejection.class, kind, error.message);
    if (reason) assert.equal(error.rejection.reason, reason);
    return error.rejection;
  }
  assert.fail("Expected refusal " + kind);
}

export function asChannel(secret) {
  return {
    async call(op, args) {
      const headers = { authorization: "Bearer " + secret, "idempotency-key": randomUUID() };
      return (await home.post("/api/v2/call/" + op, args, headers, null)).read;
    },
  };
}

export const settle = (who, { card, revision }, verdict) => who.call("system.settle", { card, revision, verdict });
export const destination = (hosts, methods = ["POST"]) => ({ hosts, methods, scheme: "https", port: 443, paths: [] });

// Observe the confirmation before signing and repeating the same call.
export async function confirmed(who, op, args) {
  const idem = randomUUID();
  const { card } = await refused(who.call(op, args, { idem }), "confirmation_required");
  assert.equal((await who.card(card)).kind, "fresh_confirmation");
  await who.signs(card);
  return who.call(op, args, { idem, confirmation: card });
}

export async function proof(run) {
  const outside = createServer({ key: readFileSync(work + "/world.key"), cert: readFileSync(work + "/world.pem") });
  const hosts = new Map();
  const connections = new Set();
  outside.on("connection", (conn) => {
    connections.add(conn);
    conn.once("close", () => connections.delete(conn));
  });
  outside.on("request", async (request, response) => {
    const host = request.headers.host;
    let handler;
    for (const [name, fn] of hosts) {
      if (name === host) {
        handler = fn;
        break;
      }
    }
    if (typeof handler !== "function") assert.fail("Unexpected destination " + host);
    const parts = [];
    for await (const part of request) parts.push(part);
    await handler(request, response, Buffer.concat(parts).toString());
  });
  outside.listen(socket);
  await once(outside, "listening");
  const alice = await login("alice");
  const sync = await alice.sync();
  const cards = sync.sub("system.cards");
  try {
    await run({ alice, sync, cards, outside, hosts });
  } finally {
    sync.close();
    outside.close();
    for (const conn of connections) conn.destroy();
  }
}
