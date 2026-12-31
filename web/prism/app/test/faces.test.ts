// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The faces of a crew: the same name has the same face wherever it is drawn,
// a drawing more changes few of them, and a face is a picture of plain shapes
// that holds nothing of whoever's name it is.

import assert from "node:assert/strict";
import { test } from "node:test";

import { type Parts, faceOf } from "../src/faces.ts";

// It is written in plain JavaScript, and says no types.
const { drawings }: { drawings(): Promise<Parts> } = await import(new URL("../../drawings.mjs", import.meta.url).href);

/** What the picture at `address` is drawn as. */
const drawnAt = (address: string): string => {
  const [, says] = /^data:image\/svg\+xml,(.*)$/.exec(address) ?? [];
  assert.ok(says !== undefined, address.slice(0, 40));
  return decodeURIComponent(says);
};
/** A part that is one circle, told from every other by its size. */
const part = (name: string, r: number): Parts["slots"][number]["parts"][number] => [name, ["", `<circle r="${r}"/>`], ["", `<circle r="${r}00"/>`]];
const few: Parts = {
  canvas: 512,
  colours: [{ fur: "#111111" }, { fur: "#222222" }, { fur: "#333333" }],
  slots: [{ slot: "head", always: true, parts: [part("one", 1)] }, { slot: "hat", always: false, parts: [part("cap", 2), part("crown", 3)] }],
};
/** Which circles stand in the face of `name`, from the back to the front. */
const wears = (parts: Parts, name: string) => [...drawnAt(faceOf(parts, name)).matchAll(/r="(\d+)"/g)].map(([, r]) => Number(r));
const names = Array.from({ length: 400 }, (_, nth) => `member ${nth}`);

test("a name has one face: these are drawn as they were in every release before", () => {
  assert.deepEqual(Object.fromEntries(["scout", "ada", "reviewer", "Éloise 7", "x"].map((name) => [name, wears(few, name)])), { scout: [1, 3], ada: [1], reviewer: [1, 2], "Éloise 7": [1, 3], x: [1, 2] });
});

test("a slot that may stay empty does so for some, and one that is always filled for none", () => {
  const worn = names.map((name) => wears(few, name));
  assert.ok(worn.every(([first]) => first === 1));
  const counts = [undefined, 2, 3].map((hat) => worn.filter(([, second]) => second === hat).length);
  for (const count of counts) assert.ok(count > 90 && count < 180, `${counts}`);
});

test("a drawing that a release adds changes the faces it is chosen for, and no other", () => {
  const [head, hat] = few.slots as [Parts["slots"][number], Parts["slots"][number]];
  const more = { ...few, slots: [head, { ...hat, parts: [...hat.parts, part("beret", 4)] }] };
  const now = names.map((name) => [wears(few, name), wears(more, name)] as const);
  for (const [before, after] of now) if (!after.includes(4)) assert.deepEqual(after, before);
  const chosen = now.filter(([, after]) => after.includes(4)).length;
  assert.ok(chosen > 60 && chosen < 140, `${chosen}`);
});

test("the shipped drawings make a face of any name: shapes in plain colours, with each of them on somebody, and nothing of the name", async () => {
  const parts = await drawings();
  const shapes = /^<svg xmlns="http:\/\/www\.w3\.org\/2000\/svg" viewBox="0 0 512 512">(?:<\/g>|<(?:g|path|circle|ellipse|rect)(?: [a-z-]+="[A-Za-z0-9 #.,()+-]*")*\/?>)+<\/svg>$/;
  for (const name of ["scout", "\"><script>alert(1)</script>", "a".repeat(64), "ノヴァ"]) {
    for (const large of [false, true]) {
      const face = drawnAt(faceOf(parts, name, large));
      assert.match(face, shapes, name);
      assert.ok(!/var\(|url\(|script|alert/.test(face), name);
    }
    assert.notEqual(faceOf(parts, name), faceOf(parts, name, true));
  }
  // Each drawing is told by its last shape, in the colours it has of its own.
  const faces = names.map((name) => drawnAt(faceOf(parts, name)));
  assert.equal(new Set(faces).size, names.length, "no two of them look alike");
  for (const { slot, parts: drawn } of parts.slots) {
    for (const [name, [, before]] of drawn) {
      const [form] = [...before.matchAll(/ d="([^"]+)"| r="([^"]+)"/g)].map(([, d, r]) => d ?? r).slice(-1);
      assert.ok(faces.some((face) => face.includes(form as string)), `${slot}/${name} is worn by nobody`);
    }
  }
});
