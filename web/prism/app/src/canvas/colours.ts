// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The colours a canvas is drawn in. A node's colour is `#rrggbb`, in lowercase
// as its home holds it, or the name of a theme colour, which stays legible in
// each theme. Nothing else a node says is ever given to a page as a colour.
// On a page the theme colours are the stylesheet's own, as they stand where
// the canvas does, and so are the ways its grid and its cards are drawn.

import { own } from "./checked.ts";
import type { Color, Tone } from "./types.ts";

/** Each theme colour: in light and in dark where there is no stylesheet to read, and the property a stylesheet says it by. */
const THEME: Record<string, readonly [light: string, dark: string, property: string]> = {
  ink: ["#1c1d20", "#ecebe6", "--ink-primary"],
  quiet: ["#5d6068", "#a3a6ad", "--ink-secondary"],
  ground: ["#f6f5f1", "#17181b", "--surface-canvas"],
  raised: ["#ffffff", "#212327", "--canvas-node-bg"],
  line: ["#d9d7d0", "#383b41", "--canvas-node-border"],
  grid: ["#d9d7d0", "#383b41", "--canvas-grid"],
  accent: ["#1f5fd1", "#8db3ff", "--accent"],
  red: ["#c2372b", "#ff9b8f", "--canvas-red"],
  orange: ["#b8610e", "#ffb36b", "--canvas-orange"],
  yellow: ["#f4dd7a", "#6f6222", "--canvas-yellow"],
  green: ["#1f7a45", "#7fd6a0", "--canvas-green"],
  teal: ["#11748a", "#74d2e6", "--canvas-teal"],
  blue: ["#1f5fd1", "#8db3ff", "--canvas-blue"],
  purple: ["#6c3fc4", "#c3a6ff", "--canvas-purple"],
  pink: ["#b3327f", "#ff9ed2", "--canvas-pink"],
  gray: ["#8b8d94", "#7c7f87", "--canvas-gray"],
};
const TONES: Record<Tone, string> = { plain: "line", accent: "accent", good: "green", warn: "orange", bad: "red" };
/** The colours other people's screens are marked in, by turn. */
const PEOPLE = ["purple", "teal", "orange", "pink", "green", "blue"];

/** How a theme rules its board: with dots, as a sea chart, as straw mats, or as paving. */
export const GRIDS = ["dots", "chart", "mats", "paving"] as const;
export type Grid = (typeof GRIDS)[number];
/** How a theme frames a card: plainly, in a double rule, between a scroll's rods, or engraved. */
export const FRAMES = ["plain", "double", "scroll", "engraved"] as const;
export type Frame = (typeof FRAMES)[number];

/**
 * A colour as a stylesheet says it, as `#rrggbb`. A property that is no
 * registered one is read as it was written, so a pair for light and dark is
 * told apart here. Anything else than a colour of that form is none.
 */
export function colourIn(said: string, dark: boolean): string | undefined {
  const pair = /^light-dark\(([^,()]+),([^,()]+)\)$/i.exec(said.trim());
  const one = (pair ? (pair[dark ? 2 : 1] as string) : said).trim().toLowerCase();
  if (/^#[0-9a-f]{6}$/.test(one)) return one;
  return /^#[0-9a-f]{3}$/.test(one) ? `#${[...one.slice(1)].map((digit) => digit + digit).join("")}` : undefined;
}

/** Whether the device asks for dark. */
const prefersDark = (): boolean => globalThis.matchMedia?.("(prefers-color-scheme: dark)").matches === true;

export class Palette {
  dark: boolean;
  grid: Grid = "dots";
  frame: Frame = "plain";
  #read = new Map<string, string>();

  constructor(dark = prefersDark()) {
    this.dark = dark;
  }

  /** Takes the colours as they stand at `element`, or where there is no stylesheet leaves its own. Answers whether anything is another now. */
  read(element: Element | undefined): boolean {
    const style = element && globalThis.getComputedStyle?.(element);
    if (!style) return false;
    const was = this.#sum();
    const scheme = style.getPropertyValue("color-scheme");
    this.dark = scheme.includes("dark") && (!scheme.includes("light") || prefersDark());
    this.#read = new Map(Object.entries(THEME).flatMap(([name, [, , property]]) => {
      const colour = colourIn(style.getPropertyValue(property), this.dark);
      return colour ? [[name, colour] as const] : [];
    }));
    const among = <Is extends string>(names: readonly Is[], property: string) => names.find((name) => name === style.getPropertyValue(property).trim()) ?? (names[0] as Is);
    this.grid = among(GRIDS, "--canvas-grid-form");
    this.frame = among(FRAMES, "--canvas-frame-form");
    return this.#sum() !== was;
  }

  #sum(): string {
    return [this.dark, this.grid, this.frame, ...this.#read.values()].join();
  }

  /** A theme colour, by its name. */
  theme(name: string): string {
    const known = own(THEME, name) ? name : "ink";
    return this.#read.get(known) ?? (THEME[known] as readonly string[])[this.dark ? 1 : 0] as string;
  }

  /** A node's colour as a page takes one, or `otherwise` where it names none. */
  of(colour: Color | undefined, otherwise: string): string {
    if (colour !== undefined && /^#[0-9a-f]{6}$/.test(colour)) return colour;
    return this.theme(colour !== undefined && Object.hasOwn(THEME, colour) ? colour : otherwise);
  }

  tone(tone: Tone | undefined): string {
    return this.theme(TONES[tone ?? "plain"]);
  }

  /** The colour of words on `fill`: the theme's ink where that reads on it, or before it another of the theme's that is asked for. */
  on(fill: string, first = "ink"): string {
    return wordsOn(fill, this.theme(first), this.theme("ink"));
  }

  /** The colour one other screen is marked in. */
  person(nth: number): string {
    return this.theme(PEOPLE[nth % PEOPLE.length] as string);
  }
}

/** How light a colour is to an eye, from black at 0 to white at 1, as WCAG reckons it. */
function luminance(colour: string): number {
  const [r, g, b] = [1, 3, 5].map((at) => Number.parseInt(colour.slice(at, at + 2), 16) / 255).map((part) => (part <= 0.04045 ? part / 12.92 : ((part + 0.055) / 1.055) ** 2.4)) as [number, number, number];
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}
/** The contrast of two colours, from 1 to 21. */
function contrast(one: string, other: string): number {
  const [a, b] = [luminance(one), luminance(other)];
  return (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05);
}
/** The least contrast words have with what they stand on. */
const LEGIBLE = 4.5;
/** The colour of words on `fill`: the first of `inks` that is legible there, or else a softer or a full black or white that is. Of the last two, one is legible on any colour there is. */
export const wordsOn = (fill: string, ...inks: string[]): string => [...inks, "#1c1d20", "#ecebe6", "#000000"].find((words) => contrast(words, fill) >= LEGIBLE) ?? "#ffffff";
