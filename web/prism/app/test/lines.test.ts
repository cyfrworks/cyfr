// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How the lines of a text end once it was edited in a field that ends each
// of them its own way.

import assert from "node:assert/strict";
import { test } from "node:test";

import { endedAs, fielded } from "../src/lines.ts";

const ENDS = ["\r\n", "\n", "\r"];
/** The lines of a text, each with its end. */
const linesOf = (text: string): string[] => text.match(/[^\r\n]*(?:\r\n?|\n)|[^\r\n]+$/g) ?? [];

test("whatever is done to some lines of a text, no other line has another end, and what is typed is what is read", () => {
  let cases = 0;
  const DOES: ((line: string) => string[])[] = [(line) => [line], (line) => [`${line}!`], () => [], (line) => [`${line}!`, `${line}?`], (line) => ["new", line], () => [""]];
  for (let how = 0; how < 3 ** 4; how++) {
    const ends = [0, 1, 2, 3].map((nth) => ENDS[Math.floor(how / 3 ** nth) % 3] as string);
    const text = ends.map((end, nth) => `line ${nth}${end}`).join("");
    for (let edit = 0; edit < DOES.length ** 4; edit++) {
      const does = ends.map((_, nth) => DOES[Math.floor(edit / DOES.length ** nth) % DOES.length] as (typeof DOES)[number]);
      const now = does.flatMap((does, nth) => does(`line ${nth}`)).map((line) => `${line}\n`).join("");
      const ended = endedAs(text, now);
      const lines = linesOf(ended);
      if (fielded(ended) !== now) assert.fail(`${JSON.stringify([text, now, ended])} is of other lines`);
      ends.forEach((end, nth) => {
        if (now.split("\n").includes(`line ${nth}`) && !lines.includes(`line ${nth}${end}`)) assert.fail(`line ${nth} of ${JSON.stringify([text, now, ended])} ends in another way`);
      });
      cases++;
    }
  }
  assert.equal(cases, 81 * 1296);
});

test("a line that is new or changed ends as the one it stands for, or as the one before it", () => {
  for (const [text, now, ended] of [
    ["one\r\ntwo\nthree\r\nfour", "ONE\ntwo\nTHREE\nfour", "ONE\r\ntwo\nTHREE\r\nfour"],
    ["one\r\ntwo\nthree\r\n", "one\n2\nand a half\nthree\n", "one\r\n2\nand a half\nthree\r\n"],
    ["one\ntwo\r\n", "one\ntwo\nthree\n", "one\ntwo\r\nthree\r\n"],
    ["one\ntwo\r\n", "zero\none\ntwo\n", "zero\none\ntwo\r\n"],
    ["one\r\ntwo\nthree", "one\ntwo\nthree\nfour", "one\r\ntwo\nthree\nfour"],
    // An empty line between two others that end in halves of one end.
    ["one\rtwo\nthree", "one\n\nthree", "one\r\r\nthree"],
    ["one\rtwo\r\n\nthree", "one\n\nthree", "one\r\r\nthree"],
    ["one\ntwo\r\n", "", ""],
    ["", "one\ntwo", "one\ntwo"],
  ] as const) assert.equal(endedAs(text, now), ended, JSON.stringify([text, now]));
});

test("two edits far from each other in a long text of many lines that read the same change no end between them", () => {
  const lines = Array.from({ length: 40_000 }, (_, nth) => (nth % 5 < 2 ? "" : nth % 5 === 2 ? "}" : `let x${nth};`));
  const ends = lines.map((_, nth) => ENDS[nth % 2] as string);
  const text = lines.map((line, nth) => line + ends[nth]).join("");
  const now = lines.with(3, "first").with(39_998, "last");
  assert.ok(endedAs(text, now.map((line) => `${line}\n`).join("")) === now.map((line, nth) => line + ends[nth]).join(""));
});
