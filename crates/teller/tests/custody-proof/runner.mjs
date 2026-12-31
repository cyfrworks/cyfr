// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The home's Locus, as far as it says whose a key is, and one runner of its,
// which reads what is sealed to that key. The home has neither's private half.
//
// It says {ready, public}, what its Locus says of itself, and then for each
// JSON line it reads: of {call}, writes {key}, the runner's for that call's
// attempt with the Locus's signature; and of {call, disclosed}, writes
// {digest}, the SHA-256 of what the runner reads as the answer to that call,
// or null where it can read none. It never writes what that is.

import { createHash } from "node:crypto";
import { createInterface } from "node:readline";

import { encode, open, pair } from "./browser.mjs";

const { subtle } = globalThis.crypto;
const text = new TextEncoder();
const locus = await subtle.generateKey("Ed25519", true, ["sign", "verify"]);
const runner = await pair();

const statement = ({ attempt, boot, runner: id }) =>
  ["cyfr-locus/v1/recipient/runner", runner.public_key, attempt.athanor_id, attempt.execution_id, attempt.attempt, attempt.generation, attempt.service, boot, id].join("\n");
const context = ({ attempt, boot, runner: id, member, ts, nonce }) =>
  ["cyfr-locus/v1/runtime/disclosed", attempt.athanor_id, attempt.execution_id, attempt.attempt, attempt.fence, attempt.generation, attempt.service, boot, id, member, ts, nonce].join("\n");

const say = (what) => process.stdout.write(`${JSON.stringify(what)}\n`);
const tls_key = encode(await subtle.exportKey("raw", locus.publicKey));
say({ ready: true, public: `{"loci":{"loc_proof":{"tls_key":"${tls_key}"}},"v":1}` });
for await (const line of createInterface({ input: process.stdin })) {
  const { call, disclosed } = JSON.parse(line);
  if (disclosed) {
    const read = await open(runner, "cyfr-teller/v1/runner", context(call), disclosed).catch(() => null);
    say({ digest: read && createHash("sha256").update(read).digest("hex") });
  } else {
    const signature = encode(await subtle.sign("Ed25519", locus.privateKey, text.encode(statement(call))));
    say({ key: { public_key: runner.public_key, signature } });
  }
}
