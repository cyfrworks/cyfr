// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The words for people, threads and titles that a card of the home's has as
// well: contracts/vectors/names.json holds both to them.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { type Choice, type Names, apart, called, lendable, quoted, sharedThreads, titled } from "../../shared/src/names.ts";

interface Case {
  why: string;
  everyone: [id: string, name: string | null][];
  reader: string;
}
const vectors = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/names.json", import.meta.url), "utf8")) as {
  unseen: [string, string][];
  marks: Record<"double" | "single", [string, string][]>;
  quoted: { why: string; written: string; says: string }[];
  titles: { written: string; shown: string }[];
  refused: string[];
  people: (Case & { person: string; says: string })[];
  threads: (Case & { kind: "group" | "pair"; others: string[]; seated: number; title?: string; says: string })[];
  choices: { why: string; all: Choice[]; shown: Choice[] }[];
  credentials: { why: string; all: Choice[]; shown: Choice[] }[];
};
const names = ({ everyone }: Case): Names => new Map(everyone.map(([id, name]) => [id, name ?? undefined]));

test("a title has nothing in it that nobody sees, which is what a home takes out as well", () => {
  const runs = vectors.unseen.map(([first, last]) => [parseInt(first, 16), parseInt(last, 16)] as const);
  for (let code = 0; code <= 0x10ffff; code++) {
    if (code >= 0xd800 && code <= 0xdfff) continue;
    // What makes a line or a space of it is one between two words.
    const text = titled(`a${String.fromCodePoint(code)}b`);
    const isUnseen = runs.some(([first, last]) => first <= code && code <= last);
    if (isUnseen) assert.ok(text === "ab" || text === "a b", code.toString(16));
    else assert.ok(text !== "ab", code.toString(16));
  }
  for (const { written, shown } of vectors.titles) assert.equal(titled(written), shown);
  for (const written of vectors.refused) assert.equal(titled(written), undefined);
});

test("nothing that is said between marks reads as one of them, as on a card of the home's", () => {
  const [double, single] = [vectors.marks.double, vectors.marks.single].map((runs) => new Set(runs.flatMap(([first, last]) => Array.from({ length: parseInt(last, 16) - parseInt(first, 16) + 1 }, (_, nth) => parseInt(first, 16) + nth))));
  for (let code = 0x21; code <= 0x10ffff; code++) {
    if (code >= 0xd800 && code <= 0xdfff) continue;
    const letter = String.fromCodePoint(code);
    // What is composed to another letter is that one.
    if (titled(letter) !== letter) continue;
    const says = [quoted(`a${letter}b`), quoted(`a${letter}${letter}b`)];
    if (double?.has(code)) assert.deepEqual(says, ["“a'b”", "“a'b”"], code.toString(16));
    else if (single?.has(code)) assert.deepEqual(says, [`“a${letter}b”`, "“a'b”"], code.toString(16));
    else assert.ok(!says[0]?.includes("'") && !says[1]?.includes("'"), code.toString(16));
  }
  for (const { why, written, says } of vectors.quoted) assert.equal(quoted(written), says, why);
});

test("what reads alike is told apart as on a card of the home's", () => {
  for (const { why, all, shown } of vectors.choices) assert.deepEqual(apart(all), shown, why);
  for (const { why, all, shown } of vectors.credentials) assert.deepEqual(lendable(all), shown, why);
});

test("people and threads are called as a card of the home's calls them", () => {
  for (const one of vectors.people) assert.equal(called(one.person, names(one), one.reader), one.says, one.why);
  for (const one of vectors.threads) {
    const { kind, title, others, seated, reader } = one;
    const [choice] = sharedThreads([{ thread: "sth_01a09fee-045b-770b-b745-a62792bb8798", kind, title, others, seated }], (person) => called(person, names(one), reader));
    assert.equal(choice?.[1], one.says, one.why);
  }
});
