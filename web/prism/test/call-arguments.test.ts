// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { FakeHome } from "../app/test/canvas.ts";
import { callProblem } from "./call-arguments.ts";
import { expectMalformedCall } from "./checked-calls.ts";
import { fixtureDigest, fixtureId } from "./fixture-names.ts";
import { messageSendHasWords } from "../app/src/gen/message.ts";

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

test("an identifier of another kind fails even at the right length", () => {
  assert.equal(callProblem("vault.revoke", { entry: fixtureId("ent", 1) }), undefined);
  assert.match(callProblem("vault.revoke", { entry: fixtureId("usr", 1) }) ?? "", /vault\.revoke: entry has the wrong identifier kind/);
});

test("a document is measured in UTF-8 bytes", () => {
  const { operations } = JSON.parse(readFileSync(new URL("../../../contracts/generated/conformance/feed.json", import.meta.url), "utf8"));
  const args = operations["feed.set"].calls[0].args;
  assert.equal(callProblem("feed.set", { ...args, input: { x: "é".repeat(2044) } }), undefined);
  assert.equal(callProblem("feed.set", { ...args, input: { x: "é".repeat(2045) } }), "feed.set: input exceeds the document byte limit");
});

test("an overridden asset answer still receives only valid calls", async () => {
  const home = new FakeHome();
  home.assetAnswer = async () => assert.fail("the malformed call reached the scripted answer");
  expectMalformedCall("canvas.asset", /thread has the wrong identifier kind/);
  await assert.rejects(home.asset(fixtureId("ent", 1), fixtureDigest(1)), /canvas\.asset: thread/);
});

test("message words and attachments are held to the same rule as the composer", () => {
  const photo = { name: "photo.png", media_type: "image/png", base64: "AQI=" };
  for (const body of ["", " \t\n", "\u0085", "\uFEFF", "\u200B", "\u{E0100}"]) {
    assert.equal(messageSendHasWords(body), false);
    assert.match(callProblem("message.send", { body }) ?? "", /^message\.send: body must contain visible text/);
    assert.match(callProblem("message.send", { body, attachments: [] }) ?? "", /^message\.send:/);
    assert.equal(callProblem("message.send", { body, attachments: [photo] }), undefined);
  }
  const body = "\uFEFFSee this\u0085";
  assert.equal(messageSendHasWords(body), true);
  assert.equal(callProblem("message.send", { body }), undefined);
  assert.equal(callProblem("message.send", { body, attachments: [photo] }), undefined);
});
