// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The themes as the stylesheet has them: each gives every role, legibly, in
// a scope of its own, and what is painted on a canvas is painted in the
// same colours.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { FRAMES, GRIDS, Palette, colourIn, wordsOn } from "../src/canvas/colours.ts";
import { THEMES } from "../src/themes.ts";

const css = readFileSync(fileURLToPath(new URL("../static/app.css", import.meta.url)), "utf8").replace(/\/\*[^]*?\*\//g, "");

/** Every custom property the rules for exactly `selector` set, the later over the earlier. */
function said(selector: string): Record<string, string> {
  const rules = [...css.matchAll(/([^{}]+)\{([^{}]*)\}/g)].filter(([, of]) => of?.trim() === selector);
  assert.ok(rules.length > 0, selector);
  return Object.fromEntries(rules.flatMap(([, , body = ""]) => [...body.matchAll(/(--[\w-]+):\s*([^;]+);/g)].map(([, name, value]) => [name as string, (value as string).trim()])));
}
const ROLES = said(":root, [data-theme]");
/** What a role is in a theme's scope, as a browser works it out: a colour, or the words it says. */
function look(theme: string, dark: boolean): (role: string) => string {
  const own = ["system", "light", "dark"].includes(theme) ? {} : said(`[data-theme="${theme}"]`);
  const all: Record<string, string> = { ...ROLES, ...own };
  const role = (name: string): string => (all[name] ?? assert.fail(`${name} in ${theme}`)).replace(/var\((--[\w-]+)\)/g, (_, of) => role(of));
  return (name) => colourIn(role(name), dark) ?? role(name);
}
function contrast(one: string, other: string): number {
  const light = (colour: string) => {
    const [r = 0, g = 0, b = 0] = [1, 3, 5].map((at) => Number.parseInt(colour.slice(at, at + 2), 16) / 255).map((part) => (part <= 0.04045 ? part / 12.92 : ((part + 0.055) / 1.055) ** 2.4));
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  };
  const [high = 0, low = 0] = [light(one), light(other)].sort((a, b) => b - a);
  return (high + 0.05) / (low + 0.05);
}
const looks = THEMES.flatMap(({ id, tone }) => (tone === "either" ? [false, true] : [tone === "dark"]).map((dark) => ({ id, dark, of: look(id, dark) })));

test("there are six themes, and each scope begins from every role anew", () => {
  assert.deepEqual(THEMES.map(({ id }) => id), ["system", "light", "dark", "grand-line", "hidden-leaf", "citadel"]);
  // A role that only the page's root had would be another theme's inside its scope.
  const root = Object.keys(said(":root"));
  assert.deepEqual(root.filter((name) => /^--(?:surface|ink|action|border|accent|status|wait|canvas|strip-|frame|rule|overlay)/.test(name)), []);
  for (const id of ["grand-line", "hidden-leaf", "citadel"]) assert.deepEqual(Object.keys(said(`[data-theme="${id}"]`)).filter((name) => !(name in ROLES)), [], id);
});

test("in each theme words are legible on every surface, and the outline of a control on what it stands on", () => {
  for (const { id, dark, of } of looks) {
    const holds = (least: number, inks: string[], grounds: string[]) => {
      for (const ink of inks) for (const ground of grounds) assert.ok(contrast(of(ink), of(ground)) >= least, `${ink} on ${ground} in ${id}${dark ? ", dark" : ""}: ${contrast(of(ink), of(ground)).toFixed(2)}`);
    };
    const surfaces = ["shell", "ground", "raised", "subtle", "canvas", "inset", "overlay"].map((name) => `--surface-${name}`);
    holds(4.5, ["--ink-primary", "--ink-secondary", "--ink-muted", "--accent"], surfaces);
    holds(3, ["--border-strong"], surfaces.filter((name) => name !== "--surface-inset"));
    for (const status of ["good", "warn", "bad"]) holds(4.5, [`--status-${status}`], [`--status-${status}-soft`, "--surface-raised"]);
    holds(4.5, ["--action-ink"], ["--action-bg"]);
    holds(4.5, ["--action-hover-ink"], ["--action-hover"]);
    holds(3, ["--action-bg"], ["--surface-raised"]);
    holds(4.5, ["--wait-accent"], ["--wait-surface"]);
    holds(4.5, ["--accent-strong"], ["--accent-soft"]);
    const strip = ["shell", "raised", "subtle", "inset", "overlay"].map((name) => `--strip-${name}`);
    holds(4.5, ["--strip-ink", "--strip-secondary", "--strip-muted", "--strip-accent"], strip);
    holds(3, ["--strip-outline"], ["--strip-shell", "--strip-raised"]);
    holds(4.5, ["--strip-action-ink"], ["--strip-action"]);
    holds(3, ["--strip-good"], ["--strip-shell"]);
    holds(4.5, ["--ink-primary"], ["--canvas-note-bg", "--canvas-yellow"]);
    holds(3, ["red", "orange", "green", "teal", "blue", "purple", "pink"].map((name) => `--canvas-${name}`), ["--surface-canvas"]);
  }
});

test("each theme is a look of its own, not another's in another hue", () => {
  const all = ["grand-line", "hidden-leaf", "citadel"].map((id) => look(id, id === "citadel"));
  for (const role of ["--surface-canvas", "--ink-primary", "--accent", "--action-bg", "--strip-shell", "--canvas-grid-form", "--canvas-frame-form", "--font-display", "--radius-lg"]) assert.ok(new Set(all.map((of) => of(role))).size > 1, role);
  assert.equal(new Set(all.map((of) => of("--canvas-grid-form"))).size, 3);
  assert.equal(new Set(all.map((of) => of("--canvas-frame-form"))).size, 3);
});

/** An element in a theme's scope, as a browser says its style: a property that is registered nowhere is read as it was written. */
function stands(id: string, prefersDark = false): Element {
  const own: Record<string, string> = ["system", "light", "dark"].includes(id) ? {} : said(`[data-theme="${id}"]`);
  const all: Record<string, string> = { ...ROLES, ...own };
  const written = (name: string): string => (all[name] ?? "").replace(/var\((--[\w-]+)\)/g, (_, of) => written(of));
  const scheme = { light: "light", dark: "dark", "grand-line": "light", "hidden-leaf": "light", citadel: "dark" }[id] ?? "light dark";
  Object.assign(globalThis, { matchMedia: () => ({ matches: prefersDark }), getComputedStyle: () => ({ getPropertyValue: (name: string) => (name === "color-scheme" ? scheme : ` ${written(name)}`) }) });
  return {} as Element;
}

/** Every colour a node may be filled with by its name. */
const FILLS = ["red", "orange", "yellow", "green", "teal", "blue", "purple", "pink", "gray", "accent", "raised", "ground"];

test("words are legible on any colour there is, in the theme's own ink wherever that is", () => {
  for (let red = 0; red < 256; red += 15) for (let green = 0; green < 256; green += 15) for (let blue = 0; blue < 256; blue += 15) {
    const fill = `#${[red, green, blue].map((part) => part.toString(16).padStart(2, "0")).join("")}`;
    for (const ink of ["#212821", "#ebe5d5"]) {
      const words = wordsOn(fill, ink);
      assert.ok(contrast(words, fill) >= 4.5, `${words} on ${fill}: ${contrast(words, fill).toFixed(2)}`);
      if (contrast(ink, fill) >= 4.5) assert.equal(words, ink);
    }
  }
});

test("the card of a theme or a view that is not chosen has an outline that is seen, in each theme", () => {
  const card = /\n\.look \{([^}]*)\}/.exec(css)?.[1] ?? "";
  const outline = /border: 1px solid var\((--[\w-]+)\)/.exec(card)?.[1] ?? assert.fail("no outline");
  // It is a button, on the ground a page has.
  for (const { id, dark, of } of looks) for (const ground of ["--surface-raised", "--surface-subtle"]) assert.ok(contrast(of(outline), of(ground)) >= 3, `${id}${dark ? ", dark" : ""} on ${ground}: ${contrast(of(outline), of(ground)).toFixed(2)}`);
});

test("what is painted takes its colours from the page, in each theme, and says whether any of them is another", () => {
  try {
    const palette = new Palette(false);
    assert.equal(palette.theme("ground"), "#f6f5f1", "without a page it has colours of its own");
    for (const { id, dark, of } of looks) {
      palette.read(stands(id, dark));
      assert.deepEqual(["ink", "ground", "raised", "line", "grid", "accent", "red", "yellow", "gray"].map((name) => palette.theme(name)), ["--ink-primary", "--surface-canvas", "--canvas-node-bg", "--canvas-node-border", "--canvas-grid", "--accent", "--canvas-red", "--canvas-yellow", "--canvas-gray"].map(of), id);
      assert.deepEqual([palette.dark, palette.grid, palette.frame], [dark, of("--canvas-grid-form"), of("--canvas-frame-form")], id);
      assert.ok((GRIDS as readonly string[]).includes(palette.grid) && (FRAMES as readonly string[]).includes(palette.frame));
      assert.equal(palette.read(stands(id, dark)), false, "nothing is another");
      // Words on any of its own colours are legible: a note's, or a shape's.
      for (const fill of FILLS) assert.ok(contrast(palette.on(palette.theme(fill)), palette.theme(fill)) >= 4.5, `words on ${fill} in ${id}: ${contrast(palette.on(palette.theme(fill)), palette.theme(fill)).toFixed(2)}`);
    }
    assert.equal(palette.read(stands("grand-line")), true);
  } finally {
    Reflect.deleteProperty(globalThis, "getComputedStyle");
    Reflect.deleteProperty(globalThis, "matchMedia");
  }
});

test("a colour of the stylesheet is read as light or as dark, and nothing else is taken for one", () => {
  assert.deepEqual([colourIn(" light-dark(#FFF, #101112) ", false), colourIn("light-dark(#fff,#101112)", true), colourIn("#ABCDEF", true)], ["#ffffff", "#101112", "#abcdef"]);
  for (const other of ["", "red", "rgb(1, 2, 3)", "#12345", "#11223344", "light-dark(red, #fff)", "var(--x)"]) assert.equal(colourIn(other, false), undefined, other);
});
