// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What both worlds are made with: textures that are painted here and
// nowhere loaded from, chance that falls the same way each time, words set
// to fit a board, and one place that holds what is on the graphics card
// until all of it is let go of.

import { CanvasTexture, type Material, Mesh, type MeshBasicMaterial, type MeshStandardMaterial, type Object3D, PlaneGeometry, SRGBColorSpace, type Texture } from "three";

import type { Palette } from "./colours.ts";
import type { Landmark, Link, Plan, Standing } from "./landmarks.ts";

export type Ink = CanvasRenderingContext2D;

/** Holds what must be let go of, each once. */
export class Holdings {
  readonly #held = new Set<{ dispose(): void }>();
  readonly #made = new Map<string, unknown>();

  add<Is extends { dispose(): void }>(is: Is): Is {
    this.#held.add(is);
    return is;
  }

  /** Something many are made with, made once under a name. */
  once<Is extends { dispose(): void }>(name: string, make: () => Is): Is {
    const made = this.#made.get(name) as Is | undefined;
    if (made) return made;
    const is = this.add(make());
    this.#made.set(name, is);
    return is;
  }

  dispose(): void {
    for (const held of this.#held) held.dispose();
    this.#held.clear();
    this.#made.clear();
  }
}

/** What stands for one landmark. */
export interface Raised {
  group: Object3D;
  /** How high above the ground its name goes. */
  top: number;
  /** How high the part of it is that is looked at, where that is not about its middle. */
  heart?: number;
  /** Boards that turn to whoever looks. */
  faces: Object3D[];
  /** What it does by itself, `at` seconds in. */
  moves?(at: number): void;
  holdings: Holdings;
}

/** One way of building a world. */
export interface Craft {
  /** What a landmark is made as: a landmark whose key is the same is left standing. */
  key(of: Landmark, palette: Palette): string;
  raise(of: Landmark, palette: Palette): Raised;
  /** Lays the ground for a plan, with the ways between what is joined, and lets go of the last. */
  lay(plan: Plan, links: readonly Link[]): void;
  person(of: Standing): Raised;
  /** What the world does by itself, seen from `far` metres off. */
  moves(at: number, far: number): void;
  /** A look that suits it: how far round, and how far down from straight above. */
  view: { azimuth: number; polar: number };
  dispose(): void;
}

/** The same number for the same words. */
export function hash(text: string): number {
  let sum = 2166136261;
  for (let at = 0; at < text.length; at++) sum = Math.imul(sum ^ text.charCodeAt(at), 16777619);
  return sum >>> 0;
}

/** Chance from a seed: the same falls each time. */
export function chance(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let mixed = Math.imul(state ^ (state >>> 15), 1 | state);
    mixed = (mixed + Math.imul(mixed ^ (mixed >>> 7), 61 | mixed)) ^ mixed;
    return ((mixed ^ (mixed >>> 14)) >>> 0) / 4294967296;
  };
}

/** A texture painted by `paints`. */
export function painted(width: number, height: number, paints: (ink: Ink) => void): CanvasTexture {
  const canvas = document.createElement("canvas");
  [canvas.width, canvas.height] = [width, height];
  const ink = canvas.getContext("2d");
  if (ink) paints(ink);
  const texture = new CanvasTexture(canvas);
  texture.colorSpace = SRGBColorSpace;
  texture.anisotropy = 8;
  return texture;
}

/** Words on as many lines as they need, cut where there is no more room. */
function lines(ink: Ink, text: string, width: number, most: number): { lines: string[]; isWhole: boolean } {
  const made: string[] = [];
  let line = "";
  for (const word of text.split(/\s+/)) {
    const longer = line === "" ? word : `${line} ${word}`;
    if (line !== "" && ink.measureText(longer).width > width) {
      made.push(line);
      line = word;
    } else line = longer;
  }
  made.push(line);
  const isWhole = made.length <= most && made.every((one) => ink.measureText(one).width <= width);
  const shown = made.slice(0, most);
  if (made.length > most) shown.push(`${(shown.pop() as string).slice(0, -1)}…`);
  return { lines: shown.map((one) => {
    let cut = one;
    while (cut.length > 2 && ink.measureText(cut).width > width) cut = `${cut.slice(0, -2)}…`;
    return cut;
  }), isWhole };
}

/** Sets words in the middle of a box, at the largest of `sizes` that takes them whole. */
export function set(ink: Ink, text: string, box: { x: number; y: number; w: number; h: number }, sizes: readonly number[], font: (size: number) => string, align: "center" | "left" = "center"): void {
  let best: { size: number; lines: string[] } | undefined;
  for (const size of sizes) {
    ink.font = font(size);
    const fitted = lines(ink, text, box.w, Math.max(1, Math.floor(box.h / (size * 1.18))));
    best = { size, lines: fitted.lines };
    if (fitted.isWhole) break;
  }
  if (!best) return;
  const { size, lines: shown } = best;
  ink.font = font(size);
  ink.textAlign = align;
  ink.textBaseline = "middle";
  const x = align === "center" ? box.x + box.w / 2 : box.x;
  shown.forEach((line, nth) => ink.fillText(line, x, box.y + box.h / 2 + (nth - (shown.length - 1) / 2) * size * 1.18));
}

/** The figures, rows or picture of a landmark, as they are hung in a frame. */
export function hung(ink: Ink, of: Landmark, box: { x: number; y: number; w: number; h: number }, colours: { ink: string; quiet: string; mark: string }, font: (size: number) => string): void {
  const { x, y, w, h } = box;
  if (of.picture) {
    const { image } = of.picture;
    const scale = Math.min(w / image.width, h / image.height);
    ink.drawImage(image, x + (w - image.width * scale) / 2, y + (h - image.height * scale) / 2, image.width * scale, image.height * scale);
    return;
  }
  ink.fillStyle = ink.strokeStyle = colours.mark;
  if (of.series) {
    const { values, as } = of.series;
    const [least, most] = [Math.min(0, ...values), Math.max(0, ...values)];
    const up = (value: number) => y + h - ((value - least) / (most - least || 1)) * h;
    if (as === "pie") {
      const sum = values.reduce((total, value) => total + Math.max(0, value), 0) || 1;
      let turn = -Math.PI / 2;
      values.forEach((value, nth) => {
        ink.globalAlpha = 1 - (nth % 5) * 0.17;
        ink.beginPath();
        ink.moveTo(x + w / 2, y + h / 2);
        ink.arc(x + w / 2, y + h / 2, Math.min(w, h) / 2, turn, (turn += (Math.max(0, value) / sum) * Math.PI * 2));
        ink.fill();
      });
      ink.globalAlpha = 1;
    } else if (as === "bar") values.forEach((value, nth) => ink.fillRect(x + (nth * w) / values.length + 4, Math.min(up(value), up(0)), w / values.length - 8, Math.max(2, Math.abs(up(value) - up(0)))));
    else {
      ink.lineWidth = 8;
      ink.lineJoin = "round";
      ink.beginPath();
      values.forEach((value, nth) => ink[nth === 0 ? "moveTo" : "lineTo"](x + (nth * w) / Math.max(1, values.length - 1), up(value)));
      ink.stroke();
    }
    ink.fillStyle = colours.quiet;
    ink.fillRect(x, up(0) - 1, w, 3);
    return;
  }
  const rows = of.rows ?? [];
  if (rows.length === 0) return;
  const high = Math.min(h / rows.length, 52);
  rows.forEach((row, nth) => {
    ink.fillStyle = nth === 0 ? colours.quiet : colours.ink;
    row.forEach((cell, column) => set(ink, cell, { x: x + (column * w) / row.length + 4, y: y + nth * high, w: w / row.length - 10, h: high }, [30, 25, 21], font, "left"));
    ink.fillStyle = colours.mark;
    ink.fillRect(x, y + (nth + 1) * high - 2, w, nth === 0 ? 3 : 1);
  });
}

/** A flat board of `texture` in the world. */
export function board(holdings: Holdings, texture: Texture, width: number, height: number, material: Material & { map: Texture | null }): Mesh {
  holdings.add(texture);
  material.map = texture;
  return new Mesh(holdings.add(new PlaneGeometry(width, height)), holdings.add(material));
}

/** A material as it is while a pointer is over it, or it is chosen: the same, lit from within. */
export function lit(material: Material): Material {
  const made = material.clone() as MeshStandardMaterial & MeshBasicMaterial;
  if (made.emissive) {
    made.emissive.addScalar(0.2);
    if (made.map && !made.emissiveMap) made.emissiveMap = made.map;
    made.emissiveIntensity = Math.max(1.3, made.emissiveIntensity);
  } else if (made.color) made.color.multiplyScalar(1.2);
  return made;
}
