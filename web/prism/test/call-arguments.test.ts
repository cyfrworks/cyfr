// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { callProblem } from "./call-arguments.ts";

test("the test home names missing, unknown and misshapen arguments", () => {
  const { operations } = JSON.parse(readFileSync(new URL("../../../contracts/generated/conformance/vault.json", import.meta.url), "utf8"));
  const op = "vault.authorize";
  const args = operations[op].calls[0].args;
  assert.equal(callProblem(op, args), undefined);

  const { returns: _, ...missing } = args;
  assert.equal(callProblem(op, missing), "vault.authorize: returns is required");
  assert.equal(callProblem(op, { ...args, aside: true }), "vault.authorize: aside is unknown");
  assert.match(callProblem(op, { ...args, destination: { ...args.destination, hosts: false } }) ?? "", /vault\.authorize: destination\.hosts must be array/);
});
