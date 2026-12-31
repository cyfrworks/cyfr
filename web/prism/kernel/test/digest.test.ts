// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The digest of a wire catalog, as every program that names one makes it
// (contracts/vectors/catalog_digest.json). The kernel has no catalog to
// project: it holds what is hashed to its digest, by its own canonical form.

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { CATALOG_DIGEST } from "../src/gen/catalog_digest.ts";
import { canonical } from "../src/jcs.ts";

const vectors = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/catalog_digest.json", import.meta.url), "utf8"));
const digest = (value: unknown) => `sha256:${createHash("sha256").update(canonical(value)).digest("hex")}`;

test("a catalog's digest is that of its canonical projection", () => {
  // The generator reads the rest, which alone has the catalog.
  assert.deepEqual(Object.keys(vectors).sort(), ["catalog", "changes", "comment", "digest", "keeps", "projection"]);
  assert.equal(digest(vectors.projection), vectors.digest);
  const changed: string[] = vectors.changes.map((change: { digest: string }) => change.digest);
  assert.equal(new Set([vectors.digest, ...changed]).size, changed.length + 1);
  for (const named of [CATALOG_DIGEST, vectors.digest, ...changed]) assert.match(named, /^sha256:[0-9a-f]{64}$/);
});
