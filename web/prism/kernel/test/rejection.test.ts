// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// node --test web/prism/kernel/test/rejection.test.ts

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { classes, readRejection, stages } from "../src/wire/rejection.ts";

const vectors = JSON.parse(
  readFileSync(new URL("../../../../contracts/vectors/rejection.json", import.meta.url), "utf8"),
);

test("every section is held", () => {
  const { comment, ...sections } = vectors;
  assert.ok(comment);
  assert.deepEqual(Object.keys(sections).sort(), [
    "calls",
    "classes",
    "confirm",
    "refused",
    "rejections",
    "rets",
    "stages",
  ]);
  assert.deepEqual(vectors.classes, classes);
  assert.deepEqual(vectors.stages, stages);
});

test("a rejection names a card exactly when it waits for one", () => {
  const { card, rejection } = vectors.confirm;
  for (const held of [{ card, rejection }, ...vectors.rejections]) {
    const read = readRejection(held.rejection);
    assert.deepEqual(read, held.rejection, held.why);
    const named = read?.class === "confirmation_required" ? read.card : null;
    assert.equal(named, held.card, held.why);
  }
  for (const { why, rejection } of vectors.refused) {
    assert.equal(readRejection(rejection), undefined, why);
  }
});

test("a ret is an answer or a rejection", () => {
  for (const { why, id, ok, refusal, frame } of vectors.rets) {
    const ret = JSON.parse(frame) as { t: string; id: number; ok?: unknown; refusal?: unknown };
    assert.deepEqual([ret.t, ret.id], ["ret", id], why);
    if ("ok" in ret) assert.deepEqual(ret.ok, ok, why);
    else assert.deepEqual(readRejection(ret.refusal), refusal, why);
  }
});
