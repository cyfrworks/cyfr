// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// There is one Aqua, the logo's: one drawing of it in all that the
// pages draw, of which each picture shows a part.
//
//   node --test test/aqua.test.ts

import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { aquaFace, bath, peek } from "../shared/src/aqua.ts";
import { type Page, page } from "../app/test/page.ts";

const WEB = fileURLToPath(new URL("../..", import.meta.url));
const DRAWN = "prism/shared/src/aqua.ts";

test("nothing but the one drawing is in Aqua's colours, and it is in them once", () => {
  const files = readdirSync(WEB, { recursive: true, encoding: "utf8" }).filter((file) => /^(?:prism\/(?:app|kernel|shared)\/(?:src|static)|account\/src)\/.*\.(?:[jt]s|html|css|svg)$/.test(file));
  assert.ok(files.includes(DRAWN) && files.includes("account/src/sign.html") && files.includes("prism/app/static/app.css"), "the pages are read");
  // A stylesheet says what the colours are. Whatever takes one of them draws.
  const draws = files.filter((file) => /var\(--(?:cap|hat)[\w-]*\)|#cda467|#5f2e8f/.test(readFileSync(`${WEB}/${file}`, "utf8").replace(/^\s*--[\w-]+:.*$/gm, "")));
  assert.deepEqual(draws, [DRAWN]);
  const source = readFileSync(`${WEB}/${DRAWN}`, "utf8");
  for (const once of ['fill: "var(--cap-fur)"', 'fill: "var(--cap-snout)"', 'fill: "var(--hat)"']) assert.equal(source.split(once).length - 1, 1, once);
});

test("its face, its head over an edge and the whole of it in its bath are one animal, with the logo's small eyes wherever they are open", () => {
  page();
  /** What is drawn of the animal: each shape by its tag and all it says, but for what stands over it. */
  const shapes = (drawn: unknown) => (drawn as Page).all.filter(({ tagName }) => tagName === "path" || tagName === "circle").map((one) => JSON.stringify([one.tagName, ...one.attributes])).filter((one) => /--cap-|--hat/.test(one));
  const [face, head, whole] = [shapes(aquaFace()), shapes(peek()), shapes(bath())];
  assert.deepEqual(face, head);
  // Asleep it has two lines in the place of its eyes, and nothing else is another.
  const eyes = face.filter((one) => one.startsWith('["circle"'));
  assert.deepEqual(eyes.map((one) => one.includes('["r","2.5"]')), [true, true]);
  assert.deepEqual([face.filter((one) => !whole.includes(one)), whole.filter((one) => !face.includes(one)).length], [eyes, 1]);
  for (const [part, line] of [["its nostrils", "M89.3 98.8"], ["its tuft", "M93.7 56.2"], ["the lines of its cheeks", "M57.5 127.5"], ["its hat", "M106.3 52.6"]]) assert.ok(face.some((one) => one.includes(line as string)), part);
});
