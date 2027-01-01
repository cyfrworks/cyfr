// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The faces of a crew. Each is put together from CYFR's own drawings by the
// name of whoever wears it: the same name has the same face on every page and
// every computer, and nothing of it is kept or asked for. Aqua's own is a
// drawing of its own (`shared/src/aqua.ts`).
//
// A face reaches the page as a picture, in which nothing runs and nothing is
// fetched. It says nothing to whoever does not see it: the name stands beside
// it.

import { el } from "./dom.ts";
import { aquaFace } from "../../shared/src/aqua.ts";
import { SOUL } from "./settings/aqua.ts";

/** What of a part stands behind the whole character, and what before what was drawn until then: shapes, as text. */
type Layers = readonly [behind: string, before: string];

/** What a face is put together from (`drawings.mjs`). */
export interface Parts {
  canvas: number;
  /** The colours of a character, by their names in the drawings. */
  colours: readonly Readonly<Record<string, string>>[];
  /** From the back to the front. One that is not `always` filled may stay empty. */
  slots: readonly { slot: string; always: boolean; parts: readonly (readonly [name: string, small: Layers, large: Layers])[] }[];
}

/** A number for `text` that looks like chance and is the same everywhere. */
function drawnBy(text: string): number {
  let sum = 0x811c9dc5;
  for (const byte of new TextEncoder().encode(text)) sum = Math.imul(sum ^ byte, 0x01000193);
  sum = Math.imul(sum ^ (sum >>> 16), 0x85ebca6b);
  sum = Math.imul(sum ^ (sum >>> 13), 0xc2b2ae35);
  return (sum ^ (sum >>> 16)) >>> 0;
}

/**
 * Which of `all` is `name`'s: the one that comes to the highest number with it. So a drawing that a release adds
 * changes the few faces that it comes to be the highest for, and no other.
 */
function picked<One>(all: readonly One[], name: string, called: (one: One) => string): One | undefined {
  const numbers = all.map((one) => drawnBy(`${name}\n${called(one)}`));
  return all[numbers.indexOf(Math.max(...numbers))];
}

/** The face of `name` as the address of a picture, as it looks in a line of text, or `large`. */
export function faceOf({ canvas, colours, slots }: Parts, name: string, large = false): string {
  const its = picked(colours, name, ({ fur }) => `fur ${fur}`);
  const worn = slots.flatMap(({ slot, always, parts }) => {
    const part = picked(always ? parts : [undefined, ...parts], name, (one) => `${slot} ${one?.[0] ?? ""}`);
    return part ? [part[large ? 2 : 1]] : [];
  });
  const shapes = [...worn.map(([behind]) => behind), ...worn.map(([, before]) => before)].join("");
  const drawn = shapes.replace(/var\(--([a-z-]+), (#[0-9a-f]{6})\)/g, (_, named: string, own: string) => its?.[named] ?? own);
  return `data:image/svg+xml,${encodeURIComponent(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${canvas} ${canvas}">${drawn}</svg>`)}`;
}

/** The drawings, once they were read. */
let parts: Parts | undefined;
let reading: Promise<Parts> | undefined;
/** Reads the drawings once. Where that failed they are read again as the next face is drawn. */
const read = (): Promise<Parts> => (reading ??= import("./face-parts.ts").then((piece) => (parts = piece.default)).catch((error) => {
  reading = undefined;
  throw error;
}));

/** The faces that were drawn, by whose they are: a list is drawn anew with each change of it, and a face that stands there is there at once. */
const drawn = new Map<string, string>();

function pictured(from: Parts, name: string, large: boolean): string {
  const key = `${large} ${name}`;
  const address = drawn.get(key) ?? faceOf(from, name, large);
  drawn.set(key, address);
  return address;
}

/**
 * The face of the one of the crew who is called `name`, Aqua itself among them, for a line of text, or `large`. That of
 * whoever is `retired` is without its colours. The place of one is kept until the drawings are there, and without them
 * it stays empty.
 */
export function face(name: string, { large = false, retired = false }: { large?: boolean; retired?: boolean } = {}): Element {
  const look = ["face", large && "large", retired && "retired"].filter(Boolean).join(" ");
  if (name === SOUL) return aquaFace(look);
  const made = el("img", { class: look, alt: "", draggable: "false" });
  const draws = (from: Parts) => void (made.src = pictured(from, name, large));
  if (parts) draws(parts);
  else read().then(draws, () => {});
  return made;
}
