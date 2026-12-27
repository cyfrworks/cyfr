// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The colours a canvas is drawn in. A node's colour is `#rrggbb`, in lowercase
// as its home holds it, or the name of a theme colour, which stays legible in
// light and dark. Nothing else a node says is ever given to a page as a
// colour.

import { own } from "./checked.ts";
import type { Color, Tone } from "./types.ts";

/** Each theme colour, in light and in dark. */
const THEME: Record<string, readonly [light: string, dark: string]> = {
  ink: ["#1c1d20", "#ecebe6"],
  quiet: ["#5d6068", "#a3a6ad"],
  ground: ["#f6f5f1", "#17181b"],
  raised: ["#ffffff", "#212327"],
  line: ["#d9d7d0", "#383b41"],
  accent: ["#1f5fd1", "#8db3ff"],
  red: ["#c2372b", "#ff9b8f"],
  orange: ["#b8610e", "#ffb36b"],
  yellow: ["#f4dd7a", "#6f6222"],
  green: ["#1f7a45", "#7fd6a0"],
  teal: ["#11748a", "#74d2e6"],
  blue: ["#1f5fd1", "#8db3ff"],
  purple: ["#6c3fc4", "#c3a6ff"],
  pink: ["#b3327f", "#ff9ed2"],
  gray: ["#8b8d94", "#7c7f87"],
};
const TONES: Record<Tone, string> = { plain: "line", accent: "accent", good: "green", warn: "orange", bad: "red" };
/** The colours other people's screens are marked in, by turn. */
const PEOPLE = ["purple", "teal", "orange", "pink", "green", "blue"];

export class Palette {
  dark: boolean;

  constructor(dark: boolean) {
    this.dark = dark;
  }

  /** A theme colour, by its name. */
  theme(name: string): string {
    return (own(THEME, name) ?? (THEME.ink as readonly [string, string]))[this.dark ? 1 : 0];
  }

  /** A node's colour as a page takes one, or `otherwise` where it names none. */
  of(colour: Color | undefined, otherwise: string): string {
    if (colour !== undefined && /^#[0-9a-f]{6}$/.test(colour)) return colour;
    return this.theme(colour !== undefined && Object.hasOwn(THEME, colour) ? colour : otherwise);
  }

  tone(tone: Tone | undefined): string {
    return this.theme(TONES[tone ?? "plain"]);
  }

  /** The colour one other screen is marked in. */
  person(nth: number): string {
    return this.theme(PEOPLE[nth % PEOPLE.length] as string);
  }
}

/** Whether a colour is light enough for dark words on it. */
export function isLight(colour: string): boolean {
  const [r, g, b] = [1, 3, 5].map((at) => Number.parseInt(colour.slice(at, at + 2), 16)) as [number, number, number];
  return (r * 299 + g * 587 + b * 114) / 1000 > 150;
}
