// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// node --test web/prism/kernel/test/rejection.test.ts

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { isCardId, readRejection } from "../src/wire/rejection.ts";
import { classes, stages } from "../../shared/src/port.ts";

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
    // The application's to keep to (`saysNothing`, `app/test/kernel.test.ts`).
    "trouble",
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

test("a card id ends in a UUIDv7 of RFC 9562's variant, and in no other", () => {
  const { card, rejection } = vectors.confirm;
  assert.equal(card[24], "b");
  for (const variant of "0123456789abcdef") {
    const tail = `${card.slice(5, 24)}${variant}${card.slice(25)}`;
    const is = "89ab".includes(variant);
    assert.equal(isCardId(`card_${tail}`), is, variant);
    assert.equal(readRejection({ ...rejection, card: `card_${tail}` }) !== undefined, is, variant);
  }
  for (const none of [undefined, 7, "toString", "__proto__", card.toUpperCase(), `${card} `, card.replace("card_", "frm_")]) {
    assert.equal(isCardId(none), false, String(none));
  }
});
