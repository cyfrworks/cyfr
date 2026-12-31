// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The looks a person chooses among, and the ways a thread's canvas is
// walked. What a look is drawn with is the stylesheet's, under its id in
// `data-theme`: here is only what each is called.

export interface Theme {
  id: string;
  name: string;
  tagline: string;
  /** Whether it is light or dark. One that is `either` follows the device. */
  tone: "light" | "dark" | "either";
}

export const THEMES = [
  { id: "system", name: "CYFR Classic", tagline: "Follows your device, light or dark", tone: "either" },
  { id: "light", name: "CYFR Light", tagline: "Warm paper at any hour", tone: "light" },
  { id: "dark", name: "CYFR Dark", tagline: "Low light at any hour", tone: "dark" },
  { id: "grand-line", name: "Grand Line", tagline: "A sea chart in brass and navy", tone: "light" },
  { id: "hidden-leaf", name: "Hidden Leaf", tagline: "Ink on washi, sealed in vermilion", tone: "light" },
  { id: "citadel", name: "Citadel Dusk", tagline: "Obsidian and tarnished gold", tone: "dark" },
] as const satisfies readonly Theme[];
export type ThemeId = (typeof THEMES)[number]["id"];

export const LENSES = [
  { id: "studio", name: "Studio", kind: "2D", tagline: "The flat board: add notes, and move what is there." },
  { id: "voxel", name: "Voxel World", kind: "3D", tagline: "A sunlit village where each item is a building." },
  { id: "citadel", name: "Citadel Keep", kind: "3D", tagline: "A torchlit hall where each item is a monument." },
] as const;
export type LensId = (typeof LENSES)[number]["id"];

export const isTheme = (id: unknown): id is ThemeId => THEMES.some((theme) => theme.id === id);
export const isLens = (id: unknown): id is LensId => LENSES.some((lens) => lens.id === id);
