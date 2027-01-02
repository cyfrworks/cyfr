// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The faces of a crew. Each is put together from CYFR's own drawings: as its
// person chose it, which the home keeps (`avatar` of `crew.set`), and else by
// the name of whoever wears it, the same on every page and every computer.
// Aqua's own is a drawing of its own (`shared/src/aqua.ts`).
//
// A face reaches the page as a picture, in which nothing runs and nothing is
// fetched. It says nothing to whoever does not see it: the name stands beside
// it.

import { el } from "./dom.ts";
import { aquaFace } from "../../shared/src/aqua.ts";
import type { Avatar } from "./gen/crew.ts";
import type { Kernel } from "./kernel.ts";
import { SOUL } from "./settings/aqua.ts";

/** What of a part stands behind the whole character, and what before what was drawn until then: shapes, as text. */
type Layers = readonly [behind: string, before: string];

/** What a face is put together from (`drawings.mjs`). */
export interface Parts {
  canvas: number;
  /** The colours of a character, by their names in the drawings. */
  colours: readonly Readonly<Record<string, string>>[];
  /** What each of those is called: by the set, and to a person. */
  furs: readonly (readonly [name: string, title: string])[];
  /** The lights of what is lit, the set's own first: each by its name, with what it is called and the colour it is. */
  glows: readonly Named[];
  /** What the two colours of a part's own are chosen from. */
  swatches: readonly Named[];
  /** From the back to the front. One that is not `always` filled may stay empty. A part says which colours of its own it has, as it comes. */
  slots: readonly { slot: string; title: string; always: boolean; /** Where its parts lie on what a face is drawn on. */ view: readonly [x: number, y: number, width: number, height: number]; parts: readonly (readonly [name: string, small: Layers, large: Layers, tones: Tones])[] }[];
}
/** A colour of the set: its name there, what a person reads of it, and the colour. */
export type Named = readonly [name: string, title: string, colour: string];
/** The two colours of a part's own. */
export interface Tones {
  main?: string;
  accent?: string;
}

/** `colour` mixed with white, so that `share` of it is left: the core of a light. */
const paler = (colour: string, share: number): string => `#${[1, 3, 5].map((at) => Math.round(parseInt(colour.slice(at, at + 2), 16) * share + 255 * (1 - share)).toString(16).padStart(2, "0")).join("")}`;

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

/**
 * What `name` wears where nobody chose it: by the name alone. A slot that may stay empty does for some names.
 */
export function byName({ furs, colours, slots }: Parts, name: string): Avatar {
  const its = picked(colours, name, ({ fur }) => `fur ${fur}`);
  const palette = furs[colours.indexOf(its as (typeof colours)[number])]?.[0];
  const worn = slots.flatMap(({ slot, always, parts }) => {
    const part = picked(always ? parts : [undefined, ...parts], name, (one) => `${slot} ${one?.[0] ?? ""}`);
    return part ? [{ slot, part: part[0] }] : [];
  });
  return { ...(palette === undefined ? {} : { palette }), worn };
}

/**
 * The face of `name` as the address of a picture, as it looks in a line of text, or `large`: as `chosen`, and by the name
 * where nobody chose. Of what was chosen, colours that are not named are by the name, a slot that is never empty and is
 * not named is too, and a part the drawings have no more is not drawn.
 */
export function faceOf(from: Parts, name: string, large = false, chosen?: Avatar): string {
  const { canvas, colours, furs, glows, swatches, slots } = from;
  const named = byName(from, name);
  // A colour is chosen by its name, and is the one the set has by it now. One it has no more is as nobody had chosen.
  const at = (palette: string | undefined) => furs.findIndex(([called]) => called === palette);
  const coloured = (all: readonly Named[], called: string | undefined) => all.find(([one]) => one === called)?.[2];
  const glow = coloured(glows, chosen?.glow);
  const its = { ...colours[at(chosen?.palette) < 0 ? at(named.palette) : at(chosen?.palette)], ...(glow ? { glow, "glow-core": paler(glow, 0.35) } : {}) } as Record<string, string | undefined>;
  const worn = slots.flatMap(({ slot, always, parts }) => {
    const wears = (chosen ? (chosen.worn ?? []) : (named.worn ?? [])).find((one) => one.slot === slot) ?? (always ? named.worn?.find((one) => one.slot === slot) : undefined);
    const part = parts.find(([called]) => called === wears?.part);
    if (!part || !wears) return [];
    // A part's own two colours are its own: no other part is drawn in them.
    const tones: Record<string, string | undefined> = { main: coloured(swatches, wears.main), accent: coloured(swatches, wears.accent) };
    return [part[large ? 2 : 1].map((shapes) => shapes.replace(/var\(--(main|accent), (#[0-9a-f]{6})\)/g, (_, tone: string, own: string) => tones[tone] ?? own)) as unknown as Layers];
  });
  const shapes = [...worn.map(([behind]) => behind), ...worn.map(([, before]) => before)].join("");
  const drawn = shapes.replace(/var\(--([a-z-]+), (#[0-9a-f]{6})\)/g, (_, named: string, own: string) => its[named] ?? own);
  return `data:image/svg+xml,${encodeURIComponent(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${canvas} ${canvas}">${drawn}</svg>`)}`;
}

/** One part by itself, as the address of a picture: `worn` as the face of `name` would wear it, seen where its slot lies. */
export function partOf(from: Parts, name: string, worn: { slot: string; part: string; main?: string; accent?: string }, chosen?: Avatar): string {
  const slot = from.slots.find((it) => it.slot === worn.slot);
  const whole = decodeURIComponent(faceOf({ ...from, slots: slot ? [{ ...slot, always: false }] : [] }, name, true, { ...chosen, worn: [worn] }).replace(/^data:image\/svg\+xml,/, ""));
  return `data:image/svg+xml,${encodeURIComponent(whole.replace(/viewBox="[^"]*"/, `viewBox="${(slot?.view ?? [0, 0, from.canvas, from.canvas]).join(" ")}"`))}`;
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
/** What each of the crew wears whose person chose it, as the home last said. */
const chosen = new Map<string, Avatar>();
/** The faces that stand on a page, by whose they are: each is drawn anew as that one comes to wear something else. */
const standing = new Map<string, Set<WeakRef<HTMLImageElement>>>();

function pictured(from: Parts, name: string, large: boolean): string {
  const key = `${large} ${name}`;
  const address = drawn.get(key) ?? faceOf(from, name, large, chosen.get(name));
  drawn.set(key, address);
  return address;
}

/** The drawings, for whoever shows what there is to choose from. */
export const drawings = (): Promise<Parts> => (parts ? Promise.resolve(parts) : read());

/** Nobody's crew is known any more: whoever signs in next in this tab sees nothing of the last one's. */
export function forgetsFaces(): void {
  for (const name of [...chosen.keys()]) wears(name, undefined);
  titles.clear();
  [aqua, said] = [undefined, []];
  drawn.clear();
  standing.clear();
}

/** `name` wears `avatar` now, or is by its name again: the home said so, or took it. Every face of theirs that stands on a page is that one. */
export function wears(name: string, avatar: Avatar | undefined): void {
  const [was, is] = [JSON.stringify(chosen.get(name)), JSON.stringify(avatar)];
  if (was === is) return;
  if (avatar) chosen.set(name, avatar);
  else chosen.delete(name);
  for (const large of [true, false]) drawn.delete(`${large} ${name}`);
  const from = parts;
  for (const held of standing.get(name) ?? []) {
    const made = held.deref();
    if (!made) standing.get(name)?.delete(held);
    else if (from) made.src = pictured(from, name, made.classList.contains("large"));
  }
}

/** What each of the crew is called, by what they are known by, and who of them is the person's Aqua, as the crew was read last. */
const titles = new Map<string, string>();
let aqua: string | undefined;
/** What the one of the crew who is known as `name` is called, or that where it is not read yet. */
export const calledAs = (name: string): string => titles.get(name) ?? name;
/** What whoever is the person's Aqua is called. Nothing while nobody is. */
export const aquaCalled = (): string | undefined => (aqua === undefined ? undefined : calledAs(aqua));
/** Whether the one of the crew known by `name` is the Aqua, as far as that was read. */
export const isTheAqua = (name: string): boolean => aqua === name;
/** What says something of the crew by what they are called, each with the part of a page that it is said on. */
let said: { on: { isConnected?: boolean }; say: () => void }[] = [];
/** Has `say` be said once more whenever somebody of the crew is called another, or another is the Aqua, for as long as `on` is on a page. */
export const crewSays = (on: { isConnected?: boolean }, say: () => void): void => void said.push({ on, say });
/** The crew was read: `members` are called so, and the Aqua `is` that one of them. */
export function crewed(members: readonly { name: string; title: string }[], is: string | undefined): void {
  const isSame = aqua === is && members.every(({ name, title }) => titles.get(name) === title);
  for (const { name, title } of members) titles.set(name, title);
  aqua = is;
  if (isSame) return;
  said = said.filter(({ on }) => on.isConnected !== false);
  for (const { say } of said) say();
}

/** Reads what each of the crew wears and is called, all of them, and who is the Aqua: a face that stands on a page before that is by its name until then. */
export async function dressed(kernel: Pick<Kernel, "call">): Promise<void> {
  const seen = new Set<string>();
  for (let after: string | undefined, pages = 0; pages < 8; pages++) {
    const { crew } = await kernel.call("crew.list", after ? { after } : {});
    crewed(crew.members, crew.aqua.is);
    for (const { name, avatar } of crew.members) {
      seen.add(name);
      wears(name, avatar);
    }
    if ((after = crew.next) === undefined) break;
  }
  for (const name of [...chosen.keys()]) if (!seen.has(name)) wears(name, undefined);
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
  standing.set(name, (standing.get(name) ?? new Set()).add(new WeakRef(made)));
  const draws = (from: Parts) => void (made.src = pictured(from, name, large));
  if (parts) draws(parts);
  else read().then(draws, () => {});
  return made;
}
